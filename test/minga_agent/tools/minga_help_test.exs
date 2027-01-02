defmodule MingaAgent.Tools.MingaHelpTest do
  use ExUnit.Case, async: true

  alias Minga.Help.Lookup
  alias Minga.Help.Reference
  alias Minga.Help.Search
  alias Minga.Test.HelpArtifacts
  alias MingaAgent.Tool.Context
  alias MingaAgent.Tool.Executor
  alias MingaAgent.Tool.Spec
  alias MingaAgent.Tools.MingaHelp
  alias MingaEditor.UI.Picker.AproposSource

  @phrases Path.expand("../../fixtures/help/intent_queries.json", __DIR__)
  @command "Minga.Config.command/3"
  @guide "guide:minga/architecture"
  @findings "Minga.API.findings/3"
  @picker "MingaEditor.Extension.Picker.open/3"
  @sidebar_registration "MingaEditor.Extension.Sidebar.register/2"

  test "exact lookups include the installed contract, full example, aliases and availability" do
    assert {:ok, reference} = Reference.load()
    assert {:ok, entry} = Reference.lookup(reference, @command)
    context = Context.new(project_root: File.cwd!())

    assert {:ok, text} =
             Executor.execute(
               "minga_help",
               %{"query" => @command},
               MingaAgent.Tool.Registry,
               :plan,
               tool_context: context
             )

    assert text =~ "Current availability is unverified."
    assert text =~ "Minga host, build " <> Reference.build(reference)
    assert text =~ Enum.join(entry["signature"], ", ")
    assert text =~ entry["summary"]
    assert text =~ "Origin: Minga.Config"
    assert text =~ fenced_example(entry["examples"]["count_nonblank"])
    assert byte_size(text) <= 2_048
    assert String.valid?(text)

    assert {:ok, %{"status" => "entry", "text" => example}} = answer(@command <> "#example")
    assert example =~ fenced_example(entry["examples"]["count_nonblank"])
    assert {:ok, %{"text" => text}} = answer("  Minga.API.content/0\n")
    assert text =~ "Minga.API.content/1"
    assert text =~ "`content()` reads the active buffer"

    assert {:ok, %{"text" => exact_picker}} = answer(@picker)
    assert exact_picker =~ Reference.extension_prerequisite()
    assert {:ok, %{"text" => picker_hits}} = answer("select results in an extension")
    assert picker_hits =~ Reference.extension_prerequisite()

    assert {:ok, %{"text" => config_hits}} =
             answer("How can I define a command in the same session without restarting?")

    assert config_hits =~ @command
    refute config_hits =~ "Restart Minga"
  end

  test "a qualified callable name opens or lists canonical pages without reading live facts" do
    read = fn _selector -> flunk("an API name must not inspect the live editor") end

    for {query, canonical} <- [
          {"MingaEditor.Extension.Sidebar.register", @sidebar_registration},
          {"Minga.API.content", "Minga.API.content/1"},
          {"Minga.API.content/0", "Minga.API.content/1"},
          {"Minga.Config.bind/5", "Minga.Config.bind/5"}
        ] do
      assert {:ok, %{"status" => "entry", "text" => text}} =
               Lookup.call(%{"query" => query}, :host, read)

      assert [_, body] = String.split(text, "\n\n", parts: 2)
      assert String.starts_with?(body, canonical <> "\n")
    end

    assert {:ok, %{"status" => "matches", "text" => text}} =
             Lookup.call(%{"query" => "Minga.Config.bind"}, :host, read)

    assert match_ids(text) == ["Minga.Config.bind/4", "Minga.Config.bind/5"]

    assert {:ok, %{"status" => "not_found", "text" => text}} =
             Lookup.call(%{"query" => "Minga.Config.register_declared_command"}, :host, read)

    assert text =~ "No public entry with that identity"
  end

  test "sidebar placement leads the installed matches and the live picker is a separate command" do
    fact = %{
      id: "command:sidebar_picker",
      name: "sidebar_picker",
      description: "Open or close a registered sidebar",
      origin: "Built-in",
      scope: "any",
      keys: [],
      dispatch: "Eligible in this context"
    }

    for query <- ["sidebar", "right sidebar", "register an extension sidebar"] do
      assert {:ok, %{"status" => "matches", "text" => text}} =
               Lookup.call(%{"query" => query}, :host, fn :all -> {:ok, [fact]} end)

      assert [installed, live] = String.split(text, "\n\nCurrent editor commands:", parts: 2)
      assert [@sidebar_registration | _] = match_ids(installed)
      assert installed =~ "`:left`"
      assert installed =~ "`placement: :right`"
      refute installed =~ fact.id
      assert live =~ fact.id
      refute live =~ @sidebar_registration
      assert byte_size(text) <= 2_048
    end
  end

  test "exact sidebar registration lookup explains both sources and edges without a continuation" do
    assert {:ok, %{"status" => "entry", "text" => text}} = answer(@sidebar_registration)
    assert byte_size(text) <= 2_048

    for phrase <- [
          "`:left`",
          "`placement: :right`",
          "trusted `config.exs`",
          "`:config`",
          "admitted extension",
          "{:extension, name}",
          "{:error, {:invalid, :placement}}",
          "occupied edge",
          "narrow window"
        ] do
      assert text =~ phrase
    end
  end

  test "findings lookups include the whole copyable command in the compact route" do
    assert {:ok, reference} = Reference.load()
    assert {:ok, entry} = Reference.lookup(reference, @findings)
    example = fenced_example(entry["examples"]["unfinished_comments"])
    context = Context.new(project_root: File.cwd!())

    for query <- [@findings, @findings <> "#example"] do
      assert {:ok, %{"status" => "entry", "text" => text}} = answer(query)

      assert {:ok, ^text} =
               Executor.execute(
                 "minga_help",
                 %{"query" => query},
                 MingaAgent.Tool.Registry,
                 :plan,
                 tool_context: context
               )

      assert text =~ example
      assert byte_size(text) <= 2_048
      refute text =~ "Restart Minga"
    end

    assert {:ok, %{"status" => "matches", "text" => text}} =
             answer("Publish jumpable Quickfix results from my config command")

    assert text =~ @findings
    refute text =~ "Restart Minga"
  end

  test "scratch/static Help returns the version-matched minimal local extension starter and stays bounded" do
    assert {:ok, reference} = Reference.load()
    assert {:ok, entry} = Reference.lookup(reference, "Minga.Config.extension/2")
    context = Context.new(project_root: nil)

    for query <- ["create an extension", "extensions", "Minga.Config.extension/2"] do
      assert {:ok, %{"status" => "entry", "text" => text}} = answer(query)

      assert {:ok, ^text} =
               Executor.execute(
                 "minga_help",
                 %{"query" => query},
                 MingaAgent.Tool.Registry,
                 :plan,
                 tool_context: context
               )

      assert text =~ "Minga host, build " <> Reference.build(reference)
      assert text =~ "No attached editor pane is available to inspect."
      assert text =~ fenced_example(entry["examples"]["first_extension"])
      assert text =~ "~/code/minga_hello/extension.ex"
      assert text =~ ~s(extension :minga_hello, path: "~/code/minga_hello")
      assert text =~ "SPC o h"
      assert text =~ "SPC b m"
      assert text =~ "Writing source in scratch does not load or activate it."
      assert text =~ "configuration reload alone does not do it (ADR-0003)"
      assert text =~ "Help is read-only and does not grant permission to install or execute code."
      assert String.valid?(text)
      assert byte_size(text) <= 2_048
      refute text =~ "More Help:"
    end

    assert {:ok, %{"status" => "entry", "text" => example}} =
             answer("Minga.Config.extension/2#example")

    assert example =~ fenced_example(entry["examples"]["first_extension"])
    assert byte_size(example) <= 2_048
  end

  test "scratch Help finds the installed wrapping contract without claiming to inspect formatting" do
    query =
      "What handles formatting here, and how can I run something around it without losing the original behavior?"

    assert {:ok, %{"text" => text}} = answer(query)
    assert text =~ "Minga.Config.advise/3"
    assert text =~ "No attached editor pane"
    refute text =~ "Effective keys"

    assert {:ok, %{"status" => "entry", "text" => contract}} =
             answer("Minga.Config.advise/3#usage")

    assert contract =~ ":around"
    assert contract =~ ":override"
  end

  test "scratch/static Help explains unsupported inline reply widgets while offering separate surfaces" do
    assert {:ok, reference} = Reference.load()
    context = Context.new(project_root: nil)

    query =
      "build an extension that adds images, graphs, and interactive elements to assistant replies"

    assert {:ok, %{"status" => "unsupported", "text" => text}} = answer(query)

    assert {:ok, ^text} =
             Executor.execute(
               "minga_help",
               %{"query" => query},
               MingaAgent.Tool.Registry,
               :plan,
               tool_context: context
             )

    assert text =~ "Minga host, build " <> Reference.build(reference)
    assert text =~ "No attached editor pane is available to inspect."
    assert text =~ "does not support injecting images, graphs, or interactive widgets"
    assert text =~ "restarting Minga will not add that hook"
    assert text =~ "without a Minga source checkout"
    assert text =~ "Minga.Extension.Panel"
    assert text =~ "MingaEditor.Extension.Sidebar"
    assert text =~ "MingaEditor.Extension.VirtualBuffer"
    assert text =~ "MingaEditor.Extension.Picker"
    assert text =~ "Minga.Config.extension/2"
    assert text =~ "ADR-0003"
    assert text =~ "read-only"
    assert String.valid?(text)
    assert byte_size(text) <= 2_048
  end

  test "independent intent queries keep the first three supported Help rows in order" do
    assert {:ok, reference} = Reference.load()

    for %{"query" => query, "target" => target, "rival" => rival} <-
          @phrases |> File.read!() |> JSON.decode!() do
      assert {:matches, entries} = Search.query(reference, query, 3)
      expected = Enum.map(AproposSource.reference_items(entries), &elem(&1.id, 1))
      assert target in expected
      assert rank(expected, target) < rank(expected, rival)

      assert {:ok, %{"status" => "matches", "text" => text}} = answer(query)

      assert expected == match_ids(text)
    end
  end

  test "hash marks in task phrases keep the first three supported Help rows in order" do
    assert {:ok, reference} = Reference.load()

    for query <- [
          "How can a config command read the active buffer including unsaved edits? #editing",
          "Minga.Config.command/3#example of reading the unsaved buffer"
        ] do
      assert {:matches, entries} = Search.query(reference, query, 3)
      expected = Enum.map(AproposSource.reference_items(entries), &elem(&1.id, 1))
      assert "Minga.API.content/1" in expected

      assert {:ok, %{"status" => "matches", "text" => text}} = answer(query)

      assert expected == match_ids(text)
    end
  end

  test "misses, unsupported tasks, malformed arguments and unavailable reference are distinct" do
    for query <- [
          " \n ",
          "Minga.Config.nonexistent_operation/99",
          "no hopefully invalid quux",
          "Minga.Config.register_declared_command/5#example",
          @command <> "#unknown"
        ] do
      assert {:ok, %{"status" => "not_found"}} = answer(query)
    end

    assert {:ok, %{"status" => "unsupported", "text" => text}} =
             answer("Publish jumpable Quickfix results across files from my config command")

    assert text =~ "one buffer the command read"

    for invalid <- [
          nil,
          %{},
          %{"query" => 42},
          %{"query" => "valid", "path" => "file"},
          %{"query" => <<255>>},
          %{"query" => String.duplicate("é", 600)}
        ] do
      assert {:error, :invalid_arguments} = Lookup.call(invalid, :host)
    end

    assert {:ok, %{"status" => "unavailable", "text" => unavailable}} =
             Lookup.resolve(%{"query" => @command}, :host, fn ->
               {:error, :reference_unavailable}
             end)

    assert unavailable =~ "Installed Help is unavailable."
  end

  test "public type and callback IDs stay exact when retrieving sections" do
    assert {:ok, reference} = Reference.load()
    entries = Reference.entries(reference)

    for {kind, prefix} <- [{"type", "t:"}, {"callback", "c:"}] do
      assert %{"id" => id, "markdown" => markdown} =
               Enum.find(entries, &(&1["kind"] == kind and &1["documentation"] == "available"))

      assert String.starts_with?(id, prefix)

      assert {:ok, %{"status" => "entry", "text" => text}} =
               answer("help:" <> id <> "#page")

      assert text =~ id
      assert text =~ String.slice(String.trim(markdown), 0, 60)
    end
  end

  test "an internal contract is reference only and a hidden callable has no public entry" do
    assert {:ok, %{"status" => "entry", "text" => text}} =
             answer("Minga.Config.config_code_folder/1")

    assert text =~ "reference only; not a supported API"
    assert text =~ "Sources: minga"

    assert {:ok, %{"status" => "not_found", "text" => text}} =
             answer("Minga.Config.register_declared_command/5")

    assert text =~ "No public entry with that identity"
  end

  test "long pages and named examples can be retrieved completely through bounded continuations" do
    {json, receipt} = HelpArtifacts.package()
    build = "0.1.0-long-help-fixture"
    payload = json |> JSON.decode!() |> Map.replace!("app_version", build)
    inventory = receipt |> JSON.decode!() |> Map.replace!("app_version", build)
    pages = String.duplicate("Long page 🧪\n", 500)
    example = String.duplicate("IO.puts(\"Hello 🧪\")\n", 250)

    entries =
      Enum.map(payload["entries"], fn
        %{"id" => @command} = entry ->
          entry
          |> Map.update!("markdown", &(&1 <> "\n" <> pages))
          |> Map.update!("examples", &Map.put(&1, "zz_long", example))

        %{"id" => @guide} = entry ->
          %{entry | "guide_body" => ("🧪\n" <> pages) |> :zlib.gzip() |> Base.encode64()}

        %{"id" => "Minga.Config"} = entry ->
          Map.update!(entry, "markdown", &(pages <> "\n" <> &1))

        entry ->
          entry
      end)

    assert {:ok, reference} =
             Reference.validate(
               %{payload | "entries" => entries},
               build,
               payload["modules"],
               inventory
             )

    assert {:ok, entry} = Reference.lookup(reference, @command)
    assert {:ok, guide} = Reference.lookup(reference, @guide)
    load = fn -> {:ok, reference} end

    assert {:ok, %{"status" => "entry", "text" => text}} =
             Lookup.resolve(%{"query" => @command}, :worker, load)

    assert text =~ @command <> "#usage"
    assert text =~ fenced_example(entry["examples"]["count_nonblank"])
    assert byte_size(text) <= 2_048

    assert read_sections(@guide <> "#page", @guide, load) == guide["markdown"]
    assert read_sections(@command <> "#page", @command, load) == entry["markdown"]

    assert {:ok, %{"next" => _cursor, "text" => first_page}} =
             Lookup.resolve(%{"query" => "Minga.Config#page"}, :worker, load)

    operation = "[`Minga.Config.command/3`](help:Minga.Config.command/3)"
    refute first_page =~ operation
    assert read_sections("Minga.Config#page", "Minga.Config", load) =~ operation

    assert String.ends_with?(
             read_sections(@command <> "#usage", @command, load),
             String.trim(pages)
           )

    assert read_sections(@command <> "#example-zz_long", @command, load) ==
             "Example\n" <> fenced_example(example)

    assert {:ok, %{"status" => "not_found", "text" => invalid}} =
             Lookup.resolve(%{"query" => @guide <> "#page/1"}, :worker, load)

    assert invalid =~ "No such section or continuation"
  end

  test "an unreadable guide reports unavailable documentation instead of an absent entry" do
    {json, receipt} = HelpArtifacts.package()
    %{"app_version" => build} = payload = JSON.decode!(json)
    inventory = JSON.decode!(receipt)

    entries =
      Enum.map(payload["entries"], fn
        %{"id" => @guide} = entry -> %{entry | "guide_body" => Base.encode64("not gzip")}
        entry -> entry
      end)

    assert {:ok, reference} =
             Reference.validate(
               %{payload | "entries" => entries},
               build,
               payload["modules"],
               inventory
             )

    for query <- [@guide, @guide <> "#page"] do
      assert {:ok, %{"status" => "unavailable", "text" => text}} =
               Lookup.resolve(%{"query" => query}, :host, fn -> {:ok, reference} end)

      assert text =~ "Installed Help is unavailable."
    end
  end

  test "a supported worker response identifies the executing reference without a machine or path" do
    assert {:ok, reference} = Reference.load()

    assert {:ok, %{"text" => text}} =
             Lookup.resolve(%{"query" => @command}, :worker, fn -> {:ok, reference} end)

    assert text =~ "Remote worker, build " <> Reference.build(reference)
    refute text =~ Atom.to_string(node())
    refute text =~ File.cwd!()
  end

  test "the native adapter has only built-in read authority" do
    assert %Spec{
             source: :builtin,
             effect: :read_only,
             category: :agent,
             approval_level: :auto,
             capabilities: [],
             context_requirements: [:tool_context],
             parameter_schema: schema
           } = spec = MingaHelp.spec()

    assert schema == Lookup.descriptor()["inputSchema"]
    assert MingaHelp.canonical_read_only?(spec)
    refute MingaHelp.canonical_read_only?(%{spec | source: {:extension, :other}})
    refute MingaHelp.canonical_read_only?(%{spec | effect: :mutating})
    refute MingaHelp.canonical_read_only?(%{spec | approval_level: :ask})
    refute MingaHelp.canonical_read_only?(%{spec | capabilities: [:read_project]})

    refute MingaHelp.canonical_read_only?(%{
             spec
             | build: fn _context -> fn _args -> {:ok, ""} end end
           })
  end

  defp answer(query), do: Lookup.call(%{"query" => query}, :host)

  defp match_ids(text),
    do: Regex.scan(~r/^\- (\S+) \(/m, text, capture: :all_but_first) |> List.flatten()

  defp fenced_example(source), do: "```elixir\n" <> String.trim_trailing(source) <> "\n```"

  defp read_sections(query, id, load, chunks \\ []) do
    assert Enum.count_until(chunks, 12) < 12

    assert {:ok, %{"status" => "entry", "text" => text} = answer} =
             Lookup.resolve(%{"query" => query}, :worker, load)

    assert byte_size(text) <= 2_048
    assert String.valid?(text)
    [header, heading, chunk] = String.split(text, "\n\n", parts: 3)
    assert header =~ "0.1.0-long-help-fixture"
    assert String.starts_with?(heading, id <> "\n")

    case answer do
      %{"next" => cursor} ->
        assert String.starts_with?(cursor, id <> "#")
        chunk = String.replace_suffix(chunk, "\n\nMore Help: " <> cursor, "")
        read_sections(cursor, id, load, [chunk | chunks])

      _last ->
        [chunk | chunks] |> Enum.reverse() |> IO.iodata_to_binary()
    end
  end

  defp rank(ids, id), do: Enum.find_index(ids, &(&1 == id)) || length(ids)
end
