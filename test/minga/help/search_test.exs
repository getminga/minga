defmodule Minga.Help.SearchTest do
  use ExUnit.Case, async: true

  alias Minga.Help.Docs
  alias Minga.Help.Reference
  alias Minga.Help.Search

  @content "Minga.API.content/1"
  @findings "Minga.API.findings/3"
  @config_command "Minga.Config.command/3"
  @extension_command "Minga.Extension.Editor.command/3"
  @extension_picker "MingaEditor.Extension.Picker.open/3"
  @sidebar_registration "MingaEditor.Extension.Sidebar.register/2"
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

    for %{"id" => canonical, "aliases" => aliases} <- Reference.entries(reference) do
      for id <- [canonical | aliases] do
        assert {:entry, %{"id" => ^canonical}} = Search.query(reference, id, 1)
      end
    end
  end

  test "qualified callable names resolve canonical pages without counting default aliases", %{
    reference: reference
  } do
    assert {:entry, %{"id" => @sidebar_registration}} =
             Search.query(reference, "MingaEditor.Extension.Sidebar.register", 1)

    assert {:entry, %{"id" => @content}} = Search.query(reference, " Minga.API.content ", 1)

    assert {:matches, matches} = Search.query(reference, "Minga.Config.bind", 1)
    assert Enum.map(matches, & &1["id"]) == ["Minga.Config.bind/4", "Minga.Config.bind/5"]

    assert {:entry, %{"id" => "Minga.Config.bind/5"}} =
             Search.query(reference, "Minga.Config.bind/5", 1)
  end

  test "absent IDs and unrelated tasks do not fall back to general symbols", %{
    reference: reference
  } do
    for query <- [
          "",
          "   ",
          "what can I do",
          "rotate an image ninety degrees",
          "publish a list of election results",
          "buf zzz",
          "Minga.API.content/9",
          "Minga.Config.register_declared_command",
          "Minga.Config.register_declared_command/5",
          "t:MingaEditor.Extension.Sidebar.Snapshot.row/9",
          "c:MingaEditor.Extension.Picker.Source.candidates/9",
          "guide:minga/projects-unknown",
          "Enum"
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

  test "UI authoring help finds sidebar advice and replacement", %{reference: reference} do
    advice = "Minga.Config.advise/3"

    for query <- [
          "Override the built-in Sessions sidebar",
          "Customize how the sidebar session list looks",
          "Override a built-in command"
        ] do
      assert {:matches, matches} = Search.query(reference, query, 5)
      assert Enum.any?(matches, &(&1["id"] == advice))
    end

    assert {:entry, entry} = Search.query(reference, advice, 1)
    guidance = Docs.format_reference(entry)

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

      for %{"id" => id} = entry <- hits do
        assert {:ok, %{"id" => ^id}} = Reference.lookup(reference, id)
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

  test "sidebar discovery leads with registration and both placements", %{
    reference: reference
  } do
    for query <- ["sidebar", "right sidebar", "register an extension sidebar"] do
      assert {:matches, [%{"id" => @sidebar_registration, "context" => "extension"} = first | _]} =
               Search.query(reference, query, 3)

      assert first["summary"] =~ "`:left`"
      assert first["summary"] =~ "`placement: :right`"
    end
  end

  test "users can find sidebar advice and a guide by task", %{
    reference: reference
  } do
    for {query, id, context} <- [
          {"Open the file tree", "guide:minga/projects", "reference"},
          {"wrap an existing sidebar action", "Minga.Config.advise/3", "config"}
        ] do
      assert {:matches, [%{"id" => ^id, "context" => ^context} | _]} =
               Search.query(reference, query, 5)
    end

    query =
      "What handles formatting here, and how can I run something around it without losing the original behavior?"

    assert {:matches, hits} = Search.query(reference, query, 3)
    assert Enum.any?(hits, &(&1["id"] == "Minga.Config.advise/3"))
  end

  test "public module, callback, type and guide pages do not require custom search metadata", %{
    reference: reference
  } do
    for {id, kind} <- [
          {"Minga.Config.Advice", "module"},
          {"c:MingaEditor.Extension.Picker.Source.candidates/2", "callback"},
          {"t:MingaEditor.Extension.Sidebar.Snapshot.row/0", "type"},
          {"guide:minga/projects", "guide"},
          {"guide:minga_sdk/readme", "guide"}
        ] do
      assert Search.qualified_name?(id)
      assert {:entry, %{"id" => ^id, "kind" => ^kind}} = Search.query(reference, id, 1)
    end

    assert {:matches, [%{"id" => "t:Minga.Config.Advice.phase/0", "context" => "reference"} | _]} =
             Search.query(reference, "advice phase", 3)

    assert {:entry, %{"id" => "Minga.Config.Advice.register/3", "context" => "reference"}} =
             Search.query(reference, "Minga.Config.Advice.register/3", 1)
  end

  test "command lookup uses effective keys and can identify a command in a compound task" do
    format = %{name: "format_buffer", description: "Format buffer", keys: ["SPC c F"]}
    save = %{name: "save_buffer", description: "Save buffer", keys: ["SPC c f"]}
    unknown = %{name: "close_buffer", description: "Close buffer", keys: :unknown}

    facts = [unknown, save, format]
    assert Search.command_matches(facts, "SPC c F", 3) == [format]
    assert Search.command_matches(facts, "SPC c f", 3) == [save]

    query =
      "What handles formatting here, and how can I run something around it without losing the original behavior?"

    assert Search.command_matches(facts, query, 3) == [format]
  end
end
