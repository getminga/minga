defmodule Minga.LiveDefinition.SyntaxTest do
  use ExUnit.Case, async: true

  alias Minga.LiveDefinition.Syntax

  @module "Elixir.Minga.LiveDefinition.Units.Migration"
  @helper "Elixir.Minga.LiveDefinition.Units.Matcher"
  @entry {@module, "check", 1}

  test "inspects an unsaved-buffer check and an acyclic declared helper without expanding either" do
    source = ~S"""
    defmodule Minga.LiveDefinition.Units.Migration do
      def check(text) do
        rows =
          text
          |> String.split("\n", trim: false)
          |> Enum.with_index()
          |> Enum.filter(fn {line, _row} -> Minga.LiveDefinition.Units.Matcher.match?(line) end)
          |> Enum.map(fn {_line, row} -> %{line: row, column: 0, message: "Check this statement"} end)

        {:ok, "Migration safety", rows}
      end
    end
    """

    helper = """
    defmodule Minga.LiveDefinition.Units.Matcher do
      def match?(line), do: String.contains?(line, "DROP") or String.contains?(line, "TRUNCATE")
    end
    """

    assert :ok =
             Syntax.validate(
               [{"check.ex", source}, {"matcher.ex", helper}],
               [@module, @helper],
               @entry
             )
  end

  test "does not create atoms from unused local names during inspection" do
    name = "review_source_#{System.unique_integer([:positive])}"
    assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
    assert :ok = validate("#{name} = input; #{name}")
    assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
  end

  test "rejects operations outside the supported source form with a useful diagnosis" do
    assert {:error, "Unsupported call Elixir.IO.puts/1"} = validate("IO.puts(input)")
    assert {:error, "Unsupported expression in a live definition"} = validate("fn -> input end")

    assert {:error, "Recursive calls are unavailable in a live definition"} =
             validate("check(input)")

    assert {:error, "Undeclared helper " <> _name} = validate("unknown(input)")
  end

  test "rejects compiler hooks before preparation" do
    source = """
    defmodule Minga.LiveDefinition.Units.Migration do
      @on_load :init
      def init(), do: :ok
      def check(input), do: input
    end
    """

    assert {:error, "Only named fixed-arity function clauses" <> _reason} =
             Syntax.validate([{"check.ex", source}], [@module], @entry)
  end

  test "rejects unexpected module inventory and an unexported entry" do
    assert {:error, "Source does not match the declared module inventory"} =
             validate("input", [@module, @helper])

    source = """
    defmodule Minga.LiveDefinition.Units.Migration do
      defp check(input), do: input
    end
    """

    assert {:error, "The declared entry must be a public function"} =
             Syntax.validate([{"check.ex", source}], [@module], @entry)
  end

  defp validate(body, inventory \\ [@module]) do
    source = """
    defmodule Minga.LiveDefinition.Units.Migration do
      def check(input) do
        #{body}
      end
    end
    """

    Syntax.validate([{"check.ex", source}], inventory, @entry)
  end
end
