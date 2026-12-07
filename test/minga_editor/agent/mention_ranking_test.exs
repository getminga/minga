defmodule MingaEditor.Agent.MentionRankingTest do
  use ExUnit.Case, async: true

  alias MingaEditor.Agent.MentionRanking
  alias MingaEditor.Agent.MentionRanking.Signals

  @files [
    ".github/workflows/ci.yml",
    "README.md",
    "design/boards/composer.html",
    "lib/minga/agent.ex",
    "lib/minga/agent_view.ex",
    "lib/minga/view.ex",
    "macos/Sources/Views/Agent/AgentPromptView.swift",
    "macos/Sources/Views/Agent/AgentChatView.swift",
    "test/minga/agent_test.exs"
  ]

  defp rank(query, signals \\ %Signals{}, limit \\ 50),
    do: MentionRanking.rank(MentionRanking.index(@files), signals, query, limit)

  describe "a bare @" do
    test "offers only open, conversation and uncommitted files, in that order" do
      signals = %Signals{
        open: ["lib/minga/view.ex", "README.md"],
        touched: ["design/boards/composer.html", "README.md"],
        changed: MapSet.new(["test/minga/agent_test.exs", "lib/minga/agent.ex"]),
        frecency: %{"lib/minga/agent.ex" => 4}
      }

      assert rank("", signals) ==
               {[
                  "lib/minga/view.ex",
                  "README.md",
                  "design/boards/composer.html",
                  "lib/minga/agent.ex",
                  "test/minga/agent_test.exs"
                ], 5}
    end

    test "offers nothing without signals, rather than the alphabetical project" do
      assert rank("", %Signals{frecency: %{"README.md" => 9}}) == {[], 0}
    end

    test "never offers more than the limit, and drops files outside the project" do
      signals = %Signals{open: ["gone.ex" | @files]}
      assert {rows, 9} = rank("", signals, 8)
      assert Enum.count(rows) == 8
      refute "gone.ex" in rows
    end
  end

  describe "a query" do
    test "ranks an exact name, then a name prefix, then a fuzzy name match" do
      {rows, _total} = rank("agent")

      assert Enum.take(rows, 3) == [
               "macos/Sources/Views/Agent/",
               "lib/minga/agent.ex",
               "lib/minga/agent_view.ex"
             ]
    end

    test "matches characters in order on the file name, like Find file" do
      {rows, _total} = rank("agview")
      assert "macos/Sources/Views/Agent/AgentPromptView.swift" in rows
      refute "README.md" in rows
    end

    test "ignores directories unless the query has a slash" do
      {rows, _total} = rank("boards")
      assert rows == ["design/boards/"]

      {rows, _total} = rank("composer")
      assert rows == ["design/boards/composer.html"]
    end

    test "matches the full path once the query has a slash" do
      {rows, _total} = rank("agent/view")
      assert "macos/Sources/Views/Agent/AgentPromptView.swift" in rows

      {rows, _total} = rank("lib/min")
      assert hd(rows) == "lib/minga/"
      assert "lib/minga/view.ex" in rows
    end

    test "a folder takes part only on an exact or prefix name match" do
      {rows, _total} = rank("vws")
      refute "macos/Sources/Views/" in rows

      {rows, _total} = rank("view")
      assert "macos/Sources/Views/" in rows
    end

    test "breaks ties by open, conversation, uncommitted, frecency, then path" do
      signals = %Signals{
        open: ["test/minga/agent_test.exs"],
        touched: ["lib/minga/agent_view.ex"],
        changed: MapSet.new(["macos/Sources/Views/Agent/AgentChatView.swift"]),
        frecency: %{"macos/Sources/Views/Agent/AgentPromptView.swift" => 3}
      }

      {rows, _total} = rank("agent", signals)

      # The exact folder name comes first; the prefix tier follows in signal order.
      assert rows == [
               "macos/Sources/Views/Agent/",
               "test/minga/agent_test.exs",
               "lib/minga/agent_view.ex",
               "macos/Sources/Views/Agent/AgentChatView.swift",
               "macos/Sources/Views/Agent/AgentPromptView.swift",
               "lib/minga/agent.ex"
             ]
    end

    test "a folder the conversation mentioned ranks with the touched files, with or without its slash" do
      assert {["lib/minga/", "test/minga/"], 2} = rank("minga")

      for mentioned <- ["test/minga", "test/minga/"] do
        assert {["test/minga/", "lib/minga/"], 2} = rank("minga", %Signals{touched: [mentioned]})
      end
    end

    test "a query naming a folder exactly offers what is inside it, not the folder again" do
      {rows, _total} = rank("lib/minga/")
      refute "lib/minga/" in rows
      assert hd(rows) == "lib/minga/agent.ex"
    end

    test "searches every entry and counts every match beyond the limit" do
      assert {rows, total} = rank("a", %Signals{}, 2)
      assert Enum.count(rows) == 2
      assert total > 2
    end
  end

  test "tags say why a row ranked, open first" do
    signals = %Signals{
      open: ["a.ex"],
      edited: MapSet.new(["a.ex", "b.ex"]),
      changed: MapSet.new(["b.ex", "c.ex"])
    }

    assert Enum.map(~w(a.ex b.ex c.ex d.ex), &MentionRanking.tag(signals, &1)) ==
             [:open, :edited, :changed, nil]
  end
end
