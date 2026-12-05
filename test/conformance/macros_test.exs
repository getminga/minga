defmodule Minga.Conformance.MacrosTest do
  # Conformance tests invoke nvim as an OS process, so they run serially to avoid erl_child_setup EPIPE races.
  use Minga.Test.ConformanceCase, async: false

  # nvim_feedkeys with the "n" flag does not record to macro registers, so all
  # scenarios pre-populate the register and test replay only.

  @compare [:content, :cursor, :mode]

  @scenarios [
    %{
      name: "failed character change stops before macro insertion keys",
      type: :macro,
      content: "ab",
      cursor: %{line: 0, col: 0},
      register_setup: %{"a" => "cf,x\x1b"},
      keys: "@a",
      compare: @compare
    },
    %{
      name: "replay simple delete macro",
      type: :macro,
      content: "abcd\nabcd",
      cursor: %{line: 0, col: 0},
      register_setup: %{"a" => "0x$x"},
      keys: "@aj@a",
      compare: @compare,
      tags: [:known_divergence],
      known_divergence: %{
        reason: "Minga still leaves the cursor one column too far right after `$x`.",
        failures: [:cursor],
        actual: %{line: 1, col: 2}
      }
    },
    %{
      name: "replay macro with insert mode content",
      type: :macro,
      content: "one\ntwo\nthree",
      cursor: %{line: 0, col: 0},
      register_setup: %{"a" => "I-- \x1b"},
      keys: "@aj@a",
      compare: @compare
    },
    %{
      name: "replay macro with count",
      type: :macro,
      content: "one\ntwo\nthree\nfour",
      cursor: %{line: 0, col: 0},
      register_setup: %{"a" => "I-- \x1bj"},
      keys: "3@a",
      compare: @compare
    },
    %{
      name: "replay last macro with @@",
      type: :macro,
      content: "one\ntwo\nthree",
      cursor: %{line: 0, col: 0},
      register_setup: %{"a" => "I-- \x1b"},
      keys: "@aj@@",
      compare: @compare
    },
    %{
      name: "replay yank and paste macro",
      type: :macro,
      content: "hello\nworld",
      cursor: %{line: 0, col: 0},
      register_setup: %{"a" => "yyp"},
      keys: "@a",
      compare: @compare
    },
    %{
      name: "empty macro replay is no-op",
      type: :macro,
      content: "one\ntwo",
      cursor: %{line: 0, col: 0},
      register_setup: %{"a" => ""},
      keys: "@a",
      compare: @compare
    },
    %{
      name: "macro replay on last line does not crash",
      type: :macro,
      content: "one\ntwo",
      cursor: %{line: 1, col: 0},
      register_setup: %{"a" => "0x$x"},
      keys: "@a",
      compare: @compare,
      tags: [:known_divergence],
      known_divergence: %{
        reason: "Minga still leaves the cursor one column too far right after `$x`.",
        failures: [:cursor],
        actual: %{line: 1, col: 1}
      }
    },
    %{
      name: "down motion at last line stops macro before edit",
      type: :macro,
      content: "alpha\nbravo\ncharlie",
      cursor: %{line: 2, col: 0},
      register_setup: %{"a" => "j0x"},
      keys: "@a",
      compare: @compare
    },
    %{
      name: "counted playback stops at failed down motion",
      type: :macro,
      content: "alpha\nbravo\ncharlie",
      cursor: %{line: 0, col: 0},
      register_setup: %{"a" => "j0x"},
      keys: "4@a",
      compare: @compare
    },
    %{
      name: "counted replay-last stops at failed down motion",
      type: :macro,
      content: "alpha\nbravo\ncharlie",
      cursor: %{line: 0, col: 0},
      register_setup: %{"a" => "j0x"},
      keys: "@a4@@",
      compare: @compare
    },
    %{
      name: "counted motion that advances only one line still succeeds",
      type: :macro,
      content: "alpha\nbravo\ncharlie",
      cursor: %{line: 1, col: 0},
      register_setup: %{"a" => "3j0x"},
      keys: "@a",
      compare: @compare
    },
    %{
      name: "absolute motion at its destination does not abort replay",
      type: :macro,
      content: "alpha\nbravo\ncharlie",
      cursor: %{line: 0, col: 0},
      register_setup: %{"a" => "gg0x"},
      keys: "@a",
      compare: @compare
    },
    %{
      name: "nested motion failure aborts outer macro",
      type: :macro,
      content: "alpha\nbravo\ncharlie",
      cursor: %{line: 2, col: 0},
      register_setup: %{"a" => "@b0x", "b" => "j0x"},
      keys: "@a",
      compare: @compare
    },
    %{
      name: "up motion at first line stops macro before edit",
      type: :macro,
      content: "alpha\nbravo\ncharlie",
      cursor: %{line: 0, col: 0},
      register_setup: %{"a" => "k0x"},
      keys: "@a",
      compare: @compare
    },
    %{
      name: "left motion at first column stops macro before edit",
      type: :macro,
      content: "alpha",
      cursor: %{line: 0, col: 0},
      register_setup: %{"a" => "h0x"},
      keys: "@a",
      compare: @compare
    },
    %{
      name: "right motion at last column stops macro before edit",
      type: :macro,
      content: "alpha",
      cursor: %{line: 0, col: 4},
      register_setup: %{"a" => "l0x"},
      keys: "@a",
      compare: @compare
    },
    %{
      name: "failed normal find stops macro before edit",
      type: :macro,
      content: "abc",
      cursor: %{line: 0, col: 0},
      register_setup: %{"a" => "fzx"},
      commands: ["yy", "@a"],
      compare: @compare ++ [:register, :register_type]
    },
    %{
      name: "failed backward find stops macro before edit",
      type: :macro,
      content: "abc",
      cursor: %{line: 0, col: 2},
      register_setup: %{"a" => "Fzx"},
      keys: "@a",
      compare: @compare
    },
    %{
      name: "failed till stops macro before edit",
      type: :macro,
      content: "abc",
      cursor: %{line: 0, col: 0},
      register_setup: %{"a" => "tzx"},
      keys: "@a",
      compare: @compare
    },
    %{
      name: "failed backward till stops macro before edit",
      type: :macro,
      content: "abcde",
      cursor: %{line: 0, col: 2},
      register_setup: %{"a" => "Tzx"},
      keys: "@a",
      compare: @compare
    },
    %{
      name: "adjacent till succeeds without moving and macro continues",
      type: :macro,
      content: "abc",
      cursor: %{line: 0, col: 0},
      register_setup: %{"a" => "tbx"},
      keys: "@a",
      compare: @compare
    },
    %{
      name: "adjacent backward till succeeds without moving and macro continues",
      type: :macro,
      content: "abcd",
      cursor: %{line: 0, col: 2},
      register_setup: %{"a" => "Tbx"},
      keys: "@a",
      compare: @compare
    },
    %{
      name: "counted find with insufficient targets does not partially move or edit",
      type: :macro,
      content: "abcb",
      cursor: %{line: 0, col: 0},
      register_setup: %{"a" => "3fbx"},
      keys: "@a",
      compare: @compare
    },
    %{
      name: "counted till with insufficient targets stops before edit",
      type: :macro,
      content: "abcb",
      cursor: %{line: 0, col: 0},
      register_setup: %{"a" => "3tbx"},
      keys: "@a",
      compare: @compare
    },
    %{
      name: "failed same-direction repeat stops macro",
      type: :macro,
      content: "abc",
      cursor: %{line: 0, col: 0},
      register_setup: %{"a" => "fb;x"},
      keys: "@a",
      compare: @compare
    },
    %{
      name: "failed reverse-direction repeat stops macro",
      type: :macro,
      content: "abc",
      cursor: %{line: 0, col: 0},
      register_setup: %{"a" => "fb,x"},
      keys: "@a",
      compare: @compare
    },
    %{
      name: "repeat till skips adjacent target and fails when no other matches",
      type: :macro,
      content: "abc",
      cursor: %{line: 0, col: 0},
      register_setup: %{"a" => "tb;x"},
      keys: "@a",
      compare: @compare
    },
    %{
      name: "counted repeat with insufficient targets stops macro",
      type: :macro,
      content: "abcb",
      cursor: %{line: 0, col: 0},
      register_setup: %{"a" => "fb2;x"},
      keys: "@a",
      compare: @compare
    },
    %{
      name: "failed nested character search aborts the outer macro",
      type: :macro,
      content: "abc",
      cursor: %{line: 0, col: 0},
      register_setup: %{"a" => "@b0x", "b" => "fzx"},
      keys: "@a",
      compare: @compare
    },
    %{
      name: "counted macro stops on failed find after retaining successful edits",
      type: :macro,
      content: "abcbcd",
      cursor: %{line: 0, col: 0},
      register_setup: %{"a" => "fbx"},
      keys: "4@a",
      compare: @compare
    },
    %{
      name: "successful reverse repeat leaves the remembered direction unchanged",
      type: :macro,
      content: "abcbcd",
      cursor: %{line: 0, col: 0},
      register_setup: %{"a" => "2fb,;x"},
      keys: "@a",
      compare: @compare
    },
    %{
      name: "a failed find remembers the attempted target for later repeat",
      type: :macro,
      content: "abc\nazc",
      cursor: %{line: 0, col: 0},
      register_setup: %{"a" => "fbfzx"},
      commands: ["@a", "j0;x"],
      compare: @compare
    },
    %{
      name: "repeat without search history stops macro",
      type: :macro,
      content: "abc",
      cursor: %{line: 0, col: 0},
      register_setup: %{"a" => ";x"},
      keys: "@a",
      compare: @compare
    },
    %{
      name: "reverse repeat without search history stops macro",
      type: :macro,
      content: "abc",
      cursor: %{line: 0, col: 0},
      register_setup: %{"a" => ",x"},
      keys: "@a",
      compare: @compare
    },
    %{
      name: "failed final line join stops macro before delete",
      type: :macro,
      content: "first\nlast",
      cursor: %{line: 1, col: 0},
      register_setup: %{"a" => "Jx"},
      commands: ["yy", "@a"],
      compare: @compare ++ [:register]
    },
    %{
      name: "failed explicit two-line join stops its enclosing macro",
      type: :macro,
      content: "last",
      cursor: %{line: 0, col: 0},
      register_setup: %{"a" => "@bx", "b" => "2Jx"},
      keys: "2@a",
      compare: @compare
    },
    %{
      name: "an oversized join count at EOF still allows the next macro key",
      type: :macro,
      content: "last",
      cursor: %{line: 0, col: 0},
      register_setup: %{"a" => "3Jx"},
      keys: "@a",
      compare: @compare
    },
    %{
      name: "a successful join continues with the following macro edit",
      type: :macro,
      content: "one\ntwo",
      cursor: %{line: 0, col: 0},
      register_setup: %{"a" => "Jx"},
      keys: "@a",
      compare: @compare
    },
    %{
      name: "failed reverse repeat leaves the remembered direction unchanged",
      type: :macro,
      content: "abc\nabc",
      cursor: %{line: 0, col: 0},
      register_setup: %{"a" => "fb,x"},
      commands: ["@a", "j0;x"],
      compare: @compare
    }
  ]

  @spec scenarios() :: [Minga.Test.NeovimOracle.scenario()]
  def scenarios, do: @scenarios

  for scenario <- @scenarios do
    if :known_divergence in Map.get(scenario, :tags, []) do
      @tag :known_divergence
    end

    @tag scenario: scenario.name
    test scenario.name, %{oracle_results: oracle_results} do
      assert_conforms(unquote(Macro.escape(scenario)), oracle_results)
    end
  end
end
