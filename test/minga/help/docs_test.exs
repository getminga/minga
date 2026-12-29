defmodule Minga.Help.DocsTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias Minga.Help.Docs
  alias Minga.Help.Reference

  @doc false
  @spec undocumented_helper() :: :ok
  def undocumented_helper, do: :ok

  describe "format_module/1" do
    test "returns markdown for module docs" do
      content = Docs.format_module(Enum)

      assert content =~ "# Enum"
      assert content =~ "Functions for working with collections"
    end

    test "returns no documentation message for modules without docs" do
      assert Docs.format_module(__MODULE__) == "No documentation available"
    end
  end

  describe "format_function/3" do
    test "returns signature, spec, and markdown docs for a function" do
      content = Docs.format_function(Enum, :map, 2)

      assert content =~ "# Enum.map/2"
      assert content =~ "```elixir\nEnum.map(enumerable, fun)\n```"
      assert content =~ "@spec map("
      assert content =~ "Returns a list"
    end

    test "returns no documentation message for functions without docs" do
      assert Docs.format_function(__MODULE__, :undocumented_helper, 0) ==
               "No documentation available"
    end

    test "returns no documentation message for unknown functions" do
      assert Docs.format_function(Enum, :definitely_missing, 0) == "No documentation available"
    end

    test "reads general documentation for a macro and a default arity" do
      assert Docs.format_function(Kernel, :if, 2) =~ "Kernel.if(condition, clauses)"
      assert Docs.format_function(Enum, :join, 1) =~ "@spec join("
    end
  end

  describe "format_reference/1" do
    test "shows the command macro, its config context, and the copyable example" do
      assert {:ok, reference} = Reference.load()
      assert {:ok, command} = Reference.lookup(reference, "Minga.Config.command/3")

      content = Docs.format_reference(command)
      assert content =~ "# Minga.Config.command/3"
      assert content =~ "Supported macro for `config.exs`."
      assert content =~ "```elixir\nuse Minga.Config"
      assert content =~ "command :count_nonblank"
      assert content =~ "Minga.API.content(input)"
      assert content =~ "Minga.API.message("
    end

    test "shows extension context, restart requirement, and public source guidance" do
      assert {:ok, reference} = Reference.load()
      assert {:ok, entry} = Reference.lookup(reference, "MingaEditor.Extension.Picker.open/3")

      content = Docs.format_reference(entry)
      assert content =~ "# MingaEditor.Extension.Picker.open/3"
      assert content =~ "Supported function for extensions."
      assert content =~ "Restart Minga to install or change extension code"
      assert content =~ "admitted extension editor callback"
      assert content =~ "MingaEditor.Extension.Picker.Source"
      assert content =~ "`candidates/2`"
      assert content =~ "`on_select/3`"
      refute content =~ "MingaEditor.PickerUI"
      refute content =~ "MingaEditor.UI.Picker.Source"
    end

    test "starts extension command Help with the restart requirement and copyable example" do
      assert {:ok, reference} = Reference.load()
      assert {:ok, entry} = Reference.lookup(reference, "Minga.Extension.Editor.command/3")

      content = Docs.format_reference(entry)

      assert content =~
               "Restart Minga to install or change extension code\n\nDeclares an editor command this extension provides.\n\n## Declare an extension command\n\n```elixir\ncommand :org_cycle_todo"

      assert content =~ "```elixir\nMinga.Extension.Editor.command(name, description, opts)\n```"
      assert content =~ "@spec command("
    end

    test "both content arities lead to one page with both result shapes" do
      assert {:ok, reference} = Reference.load()
      assert {:ok, entry} = Reference.lookup(reference, "Minga.API.content/0")
      assert {:ok, ^entry} = Reference.lookup(reference, "Minga.API.content/1")

      content = Docs.format_reference(entry)
      assert content =~ "# Minga.API.content/1"
      assert content =~ "Also available as `Minga.API.content/0`."
      assert content =~ "{:ok, text}"
      assert content =~ "{:error, :no_buffer}"
    end

    test "formats Minga.Config.extension/2 with the local starter, verification, and ADR-0003 boundary" do
      assert {:ok, reference} = Reference.load()
      assert {:ok, entry} = Reference.lookup(reference, "Minga.Config.extension/2")

      content = Docs.format_reference(entry)
      assert content =~ "# Minga.Config.extension/2"
      assert content =~ "Supported function for `config.exs`."
      assert content =~ "~/code/minga_hello/extension.ex"
      assert content =~ ~s(extension :minga_hello, path: "~/code/minga_hello")
      assert content =~ "SPC o h"
      assert content =~ "SPC b m"
      assert content =~ "ADR-0003"
      assert content =~ "read-only"
    end
  end

  test "formats macro specs without the BEAM caller, preserving constraints" do
    [{module, beam}] =
      Code.compile_string("""
      defmodule Minga.Help.DocsTest.SpecFixture do
        @compile :debug_info
        @spec sample(value) :: value when value: binary()
        defmacro sample(value), do: value
      end
      """)

    on_exit(fn -> :code.delete(module) end)
    assert {:ok, specs} = Code.Typespec.fetch_specs(beam)

    assert Docs.format_matching_specs(specs, {:macro, :sample}, 1) ==
             ["@spec sample(value) :: value when value: binary()"]
  end
end
