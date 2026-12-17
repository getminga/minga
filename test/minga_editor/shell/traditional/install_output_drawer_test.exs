defmodule MingaEditor.Shell.Traditional.InstallOutputDrawerTest do
  use ExUnit.Case, async: true

  alias MingaEditor.Shell.Traditional.InstallOutputDrawer

  @output """
  Resolving Hex dependencies...
  Resolution completed in 0.12s
  * Getting minga_knowledge_graph (Hex package)
  ** (Mix) httpc request failed: {:failed_connect, repo.hex.pm:443, :timeout}

  """

  test "follows a running install and copies its lines, keeping a line that is still being written" do
    drawer = InstallOutputDrawer.new(:minga_org, self(), 1, "Resolving\n==> minga")
    assert drawer.lines == {"Resolving", "==> minga"}
    assert drawer.follow?
    assert drawer.cursor == nil

    drawer = InstallOutputDrawer.refresh(drawer, "Resolving\n==> minga_org\nok\n", 2)
    assert drawer.lines == {"Resolving", "==> minga_org", "ok"}
    assert drawer.offer == 1
  end

  test "output the installer trimmed from the top is a new offer, so the frontend gets every line again" do
    drawer = InstallOutputDrawer.new(:minga_org, self(), 1, "one\ntwo\nthree\n")

    # The installer dropped "one" and "two" to stay under its limit; the count grew anyway.
    drawer = InstallOutputDrawer.refresh(drawer, "three\nfour\nfive\nsix\n", 2)
    assert drawer.lines == {"three", "four", "five", "six"}
    assert drawer.offer == 2

    # Identical lines at the same places still continue what the frontend holds.
    drawer = InstallOutputDrawer.refresh(drawer, "three\nfour\nfive\nsix\nseven\n", 3)
    assert drawer.offer == 2
  end

  test "a failure tints the line that carries the reason and puts the cursor on it" do
    drawer =
      :minga_knowledge_graph
      |> InstallOutputDrawer.new(self(), 1, @output)
      |> InstallOutputDrawer.failed(
        "** (Mix) httpc request failed: {:failed_connect, repo.hex.pm:443, :timeout}"
      )

    assert drawer.failing == 3
    assert drawer.cursor == 3
    refute drawer.follow?
    assert InstallOutputDrawer.failed?(drawer)
  end

  test "a reason no line carries tints the last line that is not blank" do
    drawer =
      :minga_knowledge_graph
      |> InstallOutputDrawer.new(self(), 1, @output)
      |> InstallOutputDrawer.failed("repo.hex.pm did not answer.")

    assert drawer.failing == 3
  end

  test "moving the cursor stops following and stays inside the output" do
    drawer = InstallOutputDrawer.new(:minga_org, self(), 1, "a\nb\nc\n")

    moved = InstallOutputDrawer.move(drawer, :previous)
    assert moved.cursor == 1
    refute moved.follow?

    assert InstallOutputDrawer.move(moved, :next).cursor == 2

    assert moved
           |> InstallOutputDrawer.move(:next)
           |> InstallOutputDrawer.move(:next)
           |> Map.get(:cursor) == 2

    assert InstallOutputDrawer.select(drawer, 0).cursor == 0
    assert InstallOutputDrawer.select(drawer, 9) == drawer
  end

  test "a retry starts a new run: a new offer, no lines, no tint, following again" do
    drawer =
      :minga_knowledge_graph
      |> InstallOutputDrawer.new(self(), 1, @output)
      |> InstallOutputDrawer.failed("** (Mix) httpc request failed")
      |> InstallOutputDrawer.restart(2, "")

    assert %InstallOutputDrawer{offer: 2, lines: {}, failing: nil, cursor: nil, follow?: true} =
             drawer

    refute InstallOutputDrawer.failed?(drawer)
  end

  test "a failed run with no output is still failed, with no line to tint" do
    drawer =
      :minga_knowledge_graph
      |> InstallOutputDrawer.new(self(), 1, "")
      |> InstallOutputDrawer.failed("repo.hex.pm did not answer.")

    assert InstallOutputDrawer.failed?(drawer)
    assert drawer.failing == nil
  end
end
