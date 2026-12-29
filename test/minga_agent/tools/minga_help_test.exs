defmodule MingaAgent.Tools.MingaHelpTest do
  use ExUnit.Case, async: true

  alias Minga.Help.Lookup
  alias Minga.Help.Reference
  alias Minga.Help.Search
  alias MingaAgent.Tool.Context
  alias MingaAgent.Tool.Executor
  alias MingaAgent.Tool.Spec
  alias MingaAgent.Tools.MingaHelp
  alias MingaEditor.UI.Picker.AproposSource

  @phrases Path.expand("../../fixtures/help/intent_queries.json", __DIR__)
  @command "Minga.Config.command/3"
  @findings "Minga.API.findings/3"
  @picker "MingaEditor.Extension.Picker.open/3"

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

      assert expected ==
               Regex.scan(~r/^\- (\S+) \(/m, text, capture: :all_but_first) |> List.flatten()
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

      assert expected ==
               Regex.scan(~r/^\- (\S+) \(/m, text, capture: :all_but_first) |> List.flatten()
    end
  end

  test "misses, unsupported tasks, malformed arguments and unavailable reference are distinct" do
    for query <- [
          " \n ",
          "Minga.Buffer.content/1",
          "no hopefully invalid quux",
          "Minga.Buffer.content/1#example",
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

  test "long documentation leaves complete sections and stable retrieval IDs" do
    ebin = Application.app_dir(:minga, "ebin")
    assert {:ok, digests} = Reference.module_digests(ebin)
    build = "0.1.0-long-help-fixture"
    payload = Reference.Builder.payload!(ebin, build, digests)

    entries =
      Enum.map(payload["entries"], fn entry ->
        if entry["id"] == @command do
          Map.update!(
            entry,
            "markdown",
            &(&1 <> "\n" <> String.duplicate("Long Help text 🧪. ", 250))
          )
        else
          entry
        end
      end)

    assert {:ok, reference} =
             Reference.validate(%{payload | "entries" => entries}, build, digests)

    assert {:ok, entry} = Reference.lookup(reference, @command)
    load = fn -> {:ok, reference} end

    assert {:ok, %{"status" => "entry", "text" => text}} =
             Lookup.resolve(%{"query" => @command}, :worker, load)

    assert text =~ @command <> "#usage"
    assert text =~ fenced_example(entry["examples"]["count_nonblank"])
    assert byte_size(text) <= 2_048
    assert String.valid?(text)

    assert {:ok, %{"status" => "section_too_large"}} =
             Lookup.resolve(%{"query" => @command <> "#usage"}, :worker, load)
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
           } = MingaHelp.spec()

    assert schema == Lookup.descriptor()["inputSchema"]
  end

  defp answer(query), do: Lookup.call(%{"query" => query}, :host)

  defp fenced_example(source), do: "```elixir\n" <> String.trim_trailing(source) <> "\n```"

  defp rank(ids, id), do: Enum.find_index(ids, &(&1 == id)) || length(ids)
end
