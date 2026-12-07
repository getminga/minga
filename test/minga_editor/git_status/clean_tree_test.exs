defmodule MingaEditor.GitStatus.CleanTreeTest do
  use ExUnit.Case, async: true

  alias MingaEditor.GitStatus.CleanTree

  defp facts(ahead, behind), do: %{branch: "main", ahead: ahead, behind: behind}

  defp steps(empty), do: Enum.map(empty.actions, &{&1.id, &1.key, &1.label})

  test "a synchronized tree selects available local inspections, never remote operations" do
    empty =
      CleanTree.empty_list(Map.put(facts(0, 0), :local_actions, [:git_log, :git_blame_line]), 0)

    assert empty.glyph == "●"
    assert empty.title == "Nothing to commit on main."
    assert empty.why == "Up to date with its upstream."

    assert steps(empty) == [
             {"git_log", "L", "Show log"},
             {"git_blame_line", "B", "Blame line"}
           ]
  end

  test "missing and partial capabilities are reflected in the offered actions" do
    empty = CleanTree.empty_list(facts(0, 0), 0)
    assert empty.why == "Up to date with its upstream. Local history unavailable."
    assert steps(empty) == [{"open_config", "e", "Edit config"}]

    for {command, key, label} <- [
          {:git_log, "L", "Show log"},
          {:git_blame_line, "B", "Blame line"}
        ] do
      facts = Map.put(facts(0, 0), :local_actions, [command])
      assert steps(CleanTree.empty_list(facts, 0)) == [{Atom.to_string(command), key, label}]
    end
  end

  test "the step that moves waiting commits comes first" do
    push = {"git_status_push", "P", "Push to remote"}
    pull = {"git_status_pull", "l", "Pull updates"}
    fetch = {"git_status_fetch", "f", "Fetch updates"}

    for {ahead, behind, expected} <- [
          {2, 0, [push, pull, fetch]},
          {0, 3, [pull, fetch]},
          {1, 3, [pull, push, fetch]}
        ] do
      empty = CleanTree.empty_list(Map.put(facts(ahead, behind), :local_actions, [:git_log]), 0)
      assert steps(empty) == expected
      assert empty.selected == 0
    end
  end

  test "the why line counts the commits on each side" do
    assert CleanTree.empty_list(facts(1, 0), 0).why == "1 commit to push."
    assert CleanTree.empty_list(facts(0, 4), 0).why == "4 commits to pull."
    assert CleanTree.empty_list(facts(2, 1), 0).why == "2 commits to push, 1 commit to pull."
  end

  test "a detached or unnamed branch drops the branch from the title" do
    assert CleanTree.empty_list(%{facts(0, 0) | branch: ""}, 0).title == "Nothing to commit."
  end

  test "a cursor past the last step selects the first, and the command run is the step highlighted" do
    # The cursor was on a file row, or on Fetch before a push removed the Push step.
    for {cursor, ahead} <- [{7, 0}, {2, 0}] do
      empty = CleanTree.empty_list(facts(ahead, 0), cursor)
      assert empty.selected == 0
      highlighted = Enum.at(empty.actions, empty.selected).id
      assert Atom.to_string(CleanTree.command_at(facts(ahead, 0), cursor)) == highlighted
    end

    assert CleanTree.selected_index(facts(3, 0), 2) == 2

    assert CleanTree.commands(facts(3, 0)) == [
             :git_status_push,
             :git_status_pull,
             :git_status_fetch
           ]
  end
end
