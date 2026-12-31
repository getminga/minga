defmodule MingaEditor.UI.Picker.HelpSourceTest do
  @moduledoc false
  # The code-server test starts an isolated BEAM with its own application registry.
  use ExUnit.Case, async: false

  alias Minga.Help.Reference
  alias MingaEditor.UI.Picker
  alias MingaEditor.UI.Picker.HelpSource

  defmodule UndocumentedHelpSample do
    @moduledoc false

    @doc false
    @spec no_doc() :: :ok
    def no_doc, do: :ok
  end

  describe "candidates/1" do
    test "builds sorted module and function candidates from supplied exports" do
      items = HelpSource.candidates_from_exports([{String, [upcase: 1]}, {Enum, [map: 2]}])

      assert Enum.map(items, & &1.label) == ["Enum", "Enum.map/2", "String", "String.upcase/1"]

      assert Enum.map(items, & &1.annotation) == ["module", "function", "module", "function"]
      assert Enum.all?(items, &(&1.group == "General symbols"))

      assert Enum.all?(items, &(&1.description == ""))
      assert HelpSource.row_layout() == :aligned_rail
      assert HelpSource.label_style() == :monospaced
      assert HelpSource.confirm_word() == "describe"
    end

    test "enrich/1 populates first-line moduledoc and doc summaries and falls back cleanly" do
      items =
        HelpSource.candidates_from_exports([
          {Enum, [map: 2]},
          {UndocumentedHelpSample, [no_doc: 0]},
          {:nonexistent_help_module_xyz, [missing: 1]}
        ])

      enriched = HelpSource.enrich(items)
      by_label = Map.new(enriched, &{&1.label, &1})

      assert by_label["Enum"].description =~ "Functions for working with collections"
      assert by_label["Enum"].annotation == "module"
      assert by_label["Enum.map/2"].description != ""
      assert by_label["Enum.map/2"].description != "Function documentation"
      assert by_label["Enum.map/2"].annotation == "function"
      refute String.contains?(by_label["Enum.map/2"].description, "\n")

      assert by_label[inspect(UndocumentedHelpSample)].description == ""
      assert by_label["#{inspect(UndocumentedHelpSample)}.no_doc/0"].description == ""
      assert by_label[":nonexistent_help_module_xyz"].description == ""
      assert by_label[":nonexistent_help_module_xyz.missing/1"].description == ""
    end

    test "offers each supported arity once and distinguishes supported macros from general exports" do
      assert {:ok, reference} = Reference.load()

      exports = [
        {Minga.Config, [bind: 4, bind: 5, register_command: 3, register_declared_command: 5]},
        {Minga.API, [content: 0, content: 1, message: 1, cursor: 0]},
        {Enum, [map: 2]}
      ]

      items =
        exports |> HelpSource.candidates_from_exports() |> HelpSource.include_reference(reference)

      picker = Picker.new(items)

      for {id, kind, group} <- [
            {"Minga.Config.command/3", "macro", "Supported configuration"},
            {"Minga.Config.bind/4", "function", "Supported configuration"},
            {"Minga.Config.bind/5", "function", "Supported configuration"},
            {"Minga.API.content/0", "function", "Supported custom commands"},
            {"Minga.API.content/1", "function", "Supported custom commands"},
            {"Minga.API.message/1", "function", "Supported custom commands"},
            {"Minga.API.cursor/0", "function", "Supported custom commands"},
            {"Minga.Config.Advice", "module", "Public reference"},
            {"Minga.Config.register_command/3", "function", "Public reference"},
            {"c:MingaEditor.Extension.Picker.Source.candidates/2", "callback",
             "Public reference"},
            {"t:MingaEditor.Extension.Sidebar.Snapshot.row/0", "type", "Public reference"},
            {"guide:minga/projects", "guide", "Public reference"}
          ] do
        assert [%{id: {:reference, ^id}, annotation: ^kind, group: ^group}] =
                 Enum.filter(items, &(&1.label == id))

        assert %{id: {:reference, ^id}} = picker |> Picker.filter(id) |> Picker.selected_item()
      end

      for id <- ["Minga.Config.register_declared_command/5", "Enum.map/2"] do
        assert [%{id: {:function, _, _, _}, annotation: "function", group: "General symbols"}] =
                 Enum.filter(items, &(&1.label == id))
      end
    end

    @tag :heavy
    @tag timeout: 60_000
    test "discovers public functions and refreshes cached candidates as modules change" do
      code = ~S'''
      import ExUnit.Assertions
      alias MingaEditor.UI.Picker.Context
      alias MingaEditor.UI.Picker.HelpSource

      context =
        struct!(Context,
          buffers: nil,
          editing: nil,
          search: nil,
          viewport: nil,
          picker_ui: %{},
          capabilities: %{},
          theme: nil
        )

      labels = fn -> context |> HelpSource.candidates() |> Enum.map(& &1.label) end

      # An incomplete installation still offers general symbol names, not substitute reference entries.
      System.put_env("RELEASE_ROOT", File.cwd!())
      assert Code.ensure_loaded?(Minga.API)

      # One declared module exercises app discovery without loading the rest of the editor.
      :ok = :application.load({:application, :minga, [modules: [Minga.Buffer.EditSource]]})
      assert :code.is_loaded(Minga.Buffer.EditSource) == false
      initial = labels.()
      assert HelpSource.title(context) =~ "Help reference unavailable"
      assert MingaEditor.UI.Picker.AproposSource.title(context) =~ "Help reference unavailable"
      assert Enum.any?(HelpSource.candidates(context), &match?(%{label: "Minga.API.content/0", group: "General symbols"}, &1))
      refute "Minga.Config.command/3" in initial
      assert "Minga.Buffer.EditSource.user/0" in initial
      assert "Enum" in initial
      assert "Enum.map/2" in initial
      refute "Minga.Test.DynamicHelpCandidate" in initial

      defmodule Minga.Test.DynamicHelpCandidate do
        def hello, do: :ok
      end

      loaded = labels.()
      assert "Minga.Test.DynamicHelpCandidate.hello/0" in loaded
      refute "Minga.Test.DynamicHelpCandidate.after_reload/0" in loaded

      :code.delete(Minga.Test.DynamicHelpCandidate)
      :code.purge(Minga.Test.DynamicHelpCandidate)

      defmodule Minga.Test.DynamicHelpCandidate do
        def after_reload, do: :ok
        def hello, do: :ok
      end

      reloaded = labels.()
      assert "Minga.Test.DynamicHelpCandidate.after_reload/0" in reloaded
      assert "Minga.Test.DynamicHelpCandidate.hello/0" in reloaded
      '''

      ebin = HelpSource |> :code.which() |> List.to_string() |> Path.dirname()

      {output, status} =
        System.cmd("elixir", ["--erl", "+S 1:1", "-pa", ebin, "-e", code], stderr_to_stdout: true)

      assert status == 0, output
    end
  end
end
