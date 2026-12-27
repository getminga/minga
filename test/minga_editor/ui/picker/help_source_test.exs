defmodule MingaEditor.UI.Picker.HelpSourceTest do
  @moduledoc false
  # The code-server test starts an isolated BEAM with its own application registry.
  use ExUnit.Case, async: false

  alias MingaEditor.UI.Picker.HelpSource

  describe "candidates/1" do
    test "builds sorted module and function candidates from supplied exports" do
      items = HelpSource.candidates_from_exports([{String, [upcase: 1]}, {Enum, [map: 2]}])

      assert Enum.map(items, & &1.label) == ["Enum", "Enum.map/2", "String", "String.upcase/1"]
      assert Enum.map(items, & &1.annotation) == ["module", "function", "module", "function"]
      assert Enum.all?(items, &(&1.description == ""))
      assert HelpSource.row_layout() == :aligned_rail
      assert HelpSource.label_style() == :monospaced
      assert HelpSource.confirm_word() == "describe"
    end

    test "enrich/1 populates first-line moduledoc and doc summaries and falls back cleanly" do
      defmodule UndocumentedHelpSample do
        @spec no_doc() :: :ok
        def no_doc, do: :ok
      end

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

      # One declared module exercises app discovery without loading the entire editor.
      :ok = :application.load({:application, :minga, [modules: [Minga.Buffer.EditSource]]})
      assert :code.is_loaded(Minga.Buffer.EditSource) == false
      initial = labels.()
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
