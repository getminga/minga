defmodule Minga.Help.SearchTest do
  use ExUnit.Case, async: true

  alias Minga.Help.Lookup
  alias Minga.Help.Reference
  alias Minga.Help.Reference.Builder
  alias Minga.Help.Search

  @content "Minga.API.content/1"
  @findings "Minga.API.findings/3"
  @config_command "Minga.Config.command/3"
  @extension_command "Minga.Extension.Editor.command/3"
  @extension_picker "MingaEditor.Extension.Picker.open/3"
  @restart "Restart Minga to install or change extension code"

  setup do
    {:ok, reference} = Reference.load()
    %{reference: reference}
  end

  test "an exact ID or default alias resolves to the same canonical entry", %{
    reference: reference
  } do
    assert {:ok, entry} = Reference.lookup(reference, @content)
    assert Search.query(reference, @content, 1) == {:entry, entry}
    assert Search.query(reference, " Minga.API.content/0 ", 1) == {:entry, entry}

    for operation <- Reference.entries(reference) do
      for id <- [operation["id"] | operation["aliases"]] do
        assert {:entry, ^operation} = Search.query(reference, id, 1)
      end
    end
  end

  test "misses stay within the supported reference", %{reference: reference} do
    for query <- [
          "",
          "   ",
          "what can I do",
          "rotate an image ninety degrees",
          "publish a list of election results",
          "unsav",
          "buf zzz",
          "Minga.API.content/9",
          "Minga.Config.register_command/3",
          "MingaEditor.PickerUI.open/2",
          "MingaEditor.UI.Picker.Source",
          "Minga.Config.__keymap_scope__/2"
        ] do
      assert Search.query(reference, query, 3) == :not_found, query
    end

    assert Search.query({:error, :reference_unavailable}, "buffer content", 3) ==
             {:error, :reference_unavailable}
  end

  test "retrieves documented operations by task and ordered symbol fragments", %{
    reference: reference
  } do
    for {query, target} <- [
          {"buf cont", @content},
          {"buffer content", @content},
          {"read unsaved text", @content},
          {"make a new command", @config_command},
          {"select results in an extension", @extension_picker},
          {"jump to a line", "Minga.API.move_to/3"},
          {"where is the cursor", "Minga.API.cursor/1"},
          {"bind a key", "Minga.Config.bind/4"},
          {"open a file", "Minga.API.open/2"}
        ] do
      assert {:matches, [%{"id" => ^target}]} = Search.query(reference, query, 1)
    end

    assert Reference.lookup(reference, "buffer content") == :not_found
  end

  test "an ambiguous name preserves both authoring contexts and the extension prerequisite", %{
    reference: reference
  } do
    assert {:matches, hits} = Search.query(reference, "command", 3)
    assert %{"context" => "config"} = Enum.find(hits, &(&1["id"] == @config_command))

    assert %{"context" => "extension", "prerequisite" => @restart} =
             Enum.find(hits, &(&1["id"] == @extension_command))

    assert {:entry, %{"prerequisite" => @restart}} =
             Search.query(reference, @extension_picker, 1)
  end

  test "explicit config and same-session requests exclude extension-only choices", %{
    reference: reference
  } do
    for query <- [
          "create a config command",
          "add a command without restarting Minga",
          "register an extension command without restart"
        ] do
      assert {:matches, [%{"id" => @config_command} | _] = hits} =
               Search.query(reference, query, 10)

      refute Enum.any?(hits, &(&1["context"] == "extension"))
    end
  end

  test "requests to publish a navigable config list find the supported entry", %{
    reference: reference
  } do
    for query <- [
          "publish a navigable list of results from an ordinary config command",
          "show findings from a config command and jump to each result"
        ] do
      assert {:matches, [%{"id" => @findings} | _] = hits} = Search.query(reference, query, 3)
      refute Enum.any?(hits, &(&1["context"] == "extension"))
    end

    assert {:unsupported,
            "Config command findings can point to locations in the one buffer the command read."} =
             Search.query(reference, "Publish Quickfix results across files from config", 3)
  end

  test "UI authoring help finds sidebar advice and replacement" do
    advice = "Minga.Config.advise/3"

    for query <- [
          "Override the built-in Sessions sidebar",
          "Customize how the sidebar session list looks",
          "Override a built-in command"
        ] do
      assert {:ok, %{"status" => "matches", "text" => matches}} =
               Lookup.call(%{"query" => query}, :host)

      assert matches =~ advice
    end

    assert {:ok, %{"status" => "entry", "text" => guidance}} =
             Lookup.call(%{"query" => advice}, :host)

    assert guidance =~ ~s({:sidebar, "sessions", "view_diff"})
    assert guidance =~ "MingaEditor.Extension.Sidebar.replace"
  end

  test "independent questions rank their targets in the first three and ahead of their rivals", %{
    reference: reference
  } do
    fixture = Path.expand("../../fixtures/help/intent_queries.json", __DIR__)
    questions = fixture |> File.read!() |> JSON.decode!()
    assert Enum.count_until(questions, 16) == 15
    limit = reference |> Reference.entries() |> length()

    for %{"query" => query, "target" => target, "rival" => rival} <- questions do
      assert {:ok, _} = Reference.lookup(reference, rival)
      assert {:matches, hits} = Search.query(reference, query, limit), query
      ids = Enum.map(hits, & &1["id"])

      assert target in Enum.take(ids, 3), "#{query} returned #{inspect(ids)}"

      assert Enum.find_index(ids, &(&1 == target)) <
               (Enum.find_index(ids, &(&1 == rival)) || limit),
             "#{query} returned #{inspect(ids)}"

      assert Enum.uniq(ids) == ids
      assert {:matches, Enum.take(hits, 3)} == Search.query(reference, query, 3)

      for entry <- hits do
        assert {:ok, ^entry} = Reference.lookup(reference, entry["id"])
        assert entry["context"] != ""
        assert entry["summary"] != ""
        assert entry["origin"] != ""
      end
    end
  end

  test "fresh wording still finds shortcuts, line destinations and extension choices", %{
    reference: reference
  } do
    for {query, target} <- [
          {"I can run `toggle-sidebar` by name. How do I make Ctrl+B run it too?",
           "Minga.Config.bind/4"},
          {"I know the problem is on line 187 of this file. What’s the quickest way to get there?",
           "Minga.API.move_to/3"},
          {"My extension found several matching notes. How do I let the user pick which one to open?",
           @extension_picker}
        ] do
      assert {:matches, [%{"id" => ^target} | _]} = Search.query(reference, query, 5)
    end

    assert {:matches, [%{"id" => @config_command} | _] = hits} =
             Search.query(
               reference,
               "Can I define a new command while Minga is open and start using it right away?",
               5
             )

    refute Enum.any?(hits, &(&1["context"] == "extension"))
  end

  test "plain-language extension queries resolve to the local extension starter", %{
    reference: reference
  } do
    for query <- [
          "create an extension",
          "extensions",
          "write a local extension",
          "how do I build an extension?",
          "load an extension from path",
          "create an extension without restarting Minga"
        ] do
      assert {:entry, %{"id" => "Minga.Config.extension/2"} = entry} =
               Search.query(reference, query, 3),
             query

      assert entry["examples"]["first_extension"] =~ "defmodule MingaHello"
      assert entry["markdown"] =~ "~/code/minga_hello/extension.ex"
      assert entry["markdown"] =~ ~s(extension :minga_hello, path: "~/code/minga_hello")
    end

    assert Search.query(reference, "Minga.Config.extension/9", 3) == :not_found
  end

  test "rich-reply extension queries distinguish separate surfaces from unsupported inline widgets",
       %{reference: reference} do
    for query <- [
          "build an extension that adds images, graphs, and interactive elements to assistant replies",
          "inject a graph into an assistant reply",
          "add interactive widgets to chat responses",
          "render charts inside agent messages",
          "put an interactive chart in an assistant's reply"
        ] do
      assert {:unsupported, reason} = Search.query(reference, query, 3), query
      assert reason =~ "assistant reply"
      assert reason =~ "restarting Minga will not add that hook"
      assert reason =~ "without a Minga source checkout"
      assert reason =~ "Minga.Extension.Panel"
      assert reason =~ "MingaEditor.Extension.Sidebar"
      assert reason =~ "MingaEditor.Extension.VirtualBuffer"
      assert reason =~ "MingaEditor.Extension.Picker"
      assert reason =~ "Minga.Config.extension/2"
      assert reason =~ "ADR-0003"
      assert reason =~ "read-only"
    end

    for query <- [
          "show charts in an extension picker for assistant messages",
          "show charts in an extension picker next to assistant messages."
        ] do
      assert {:matches, [%{"id" => @extension_picker} | _]} = Search.query(reference, query, 3),
             query
    end

    for query <- [
          "how do I attach images to chat messages?",
          "How do I paste an image into a chat message?"
        ] do
      refute match?({:unsupported, _}, Search.query(reference, query, 3)), query
    end
  end

  test "stable IDs break ties and prose fragments cannot cross fields" do
    version = to_string(Application.spec(:minga, :vsn))
    payload = Application.app_dir(:minga, "ebin") |> Builder.build!(version) |> JSON.decode!()

    add = fn name, description ->
      %{
        "id" => "Minga.API.#{name}/0",
        "aliases" => [],
        "kind" => "function",
        "context" => "command",
        "signature" => ["Minga.API.#{name}()"],
        "spec" => [],
        "summary" => description,
        "markdown" => description <> "\n\n## Properties\n\nShows a cyan capsule.",
        "origin" => "Minga.API",
        "examples" => %{},
        "search_phrases" => ["inspect bookmark"],
        "search_shorthand" => []
      }
    end

    entries =
      [
        add.("pin_zeta", "Inspect a stored bookmark."),
        add.("pin_alpha", "Inspect a stored bookmark.") | payload["entries"]
      ]
      |> Enum.sort_by(& &1["id"])

    assert {:ok, reference} =
             Reference.validate(%{payload | "entries" => entries}, version, payload["modules"])

    assert {:matches, [first, second]} = Search.query(reference, "inspect a bookmark", 2)
    assert first["id"] == "Minga.API.pin_alpha/0"
    assert second["id"] == "Minga.API.pin_zeta/0"
    assert Search.query(reference, "sto cap", 3) == :not_found
    assert Search.query(reference, "cyan capsule", 3) == :not_found
  end
end
