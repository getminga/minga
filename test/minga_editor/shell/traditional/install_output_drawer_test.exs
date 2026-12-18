defmodule MingaEditor.Shell.Traditional.InstallOutputDrawerTest do
  use ExUnit.Case, async: true

  alias MingaEditor.Shell.Traditional.InstallOutputDrawer

  @output """
  Resolving Hex dependencies...
  Resolution completed in 0.12s
  * Getting minga_knowledge_graph (Hex package)
  ** (Mix) httpc request failed: {:failed_connect, repo.hex.pm:443, :timeout}

  """

  # One installer's identity, the same on every call, so runs of it compare equal.
  defp installer, do: :erlang.list_to_ref(~c"#Ref<0.1.2.3>")
  defp run(attempt), do: {installer(), attempt}

  defp texts(drawer), do: drawer |> InstallOutputDrawer.lines() |> Enum.map(&elem(&1, 1))

  test "shows only finished lines, numbered from 1, and a run's end shows the unfinished last line" do
    drawer = InstallOutputDrawer.new(:minga_org, 1, run(1), 0, "Resolving\n==> minga")
    assert InstallOutputDrawer.lines(drawer) == [{1, "Resolving"}]
    assert drawer.follow?

    drawer = InstallOutputDrawer.output(drawer, run(1), 1, "_org\nok\nCompil")

    assert InstallOutputDrawer.lines(drawer) == [
             {1, "Resolving"},
             {2, "==> minga_org"},
             {3, "ok"}
           ]

    assert InstallOutputDrawer.lines(InstallOutputDrawer.finish(drawer)) ==
             [{1, "Resolving"}, {2, "==> minga_org"}, {3, "ok"}, {4, "Compil"}]
  end

  test "a chunk of another run, or one the drawer already has, is ignored" do
    drawer = InstallOutputDrawer.new(:minga_org, 1, run(2), 3, "a\n")

    assert InstallOutputDrawer.output(drawer, run(1), 4, "old attempt\n") == drawer
    # A restarted installer counts its attempts from 1 again: its attempt 2 is still another run.
    assert InstallOutputDrawer.output(drawer, {make_ref(), 2}, 4, "other installer\n") == drawer
    assert InstallOutputDrawer.output(drawer, run(2), 3, "already in the seed\n") == drawer
    assert texts(InstallOutputDrawer.output(drawer, run(2), 4, "b\n")) == ["a", "b"]
  end

  test "lines are cleaned before they are kept" do
    drawer =
      InstallOutputDrawer.new(
        :minga_org,
        1,
        run(1),
        0,
        "\e[1;31m** (Mix)\e[0m\tfailed\r to fetch\a\r\n"
      )

    assert texts(drawer) == ["** (Mix)        failed to fetch"]
  end

  test "past the byte budget the oldest lines go and the ids of the rest stay" do
    drawer = InstallOutputDrawer.new(:minga_org, 1, run(1), 0, "", max_bytes: 12)
    drawer = InstallOutputDrawer.output(drawer, run(1), 1, "one\ntwo\nthree\nfour\n")

    assert InstallOutputDrawer.lines(drawer) == [{3, "three"}, {4, "four"}]
    assert drawer.first_id == 3

    # A selected line that is dropped moves to the oldest line kept.
    drawer = InstallOutputDrawer.select(drawer, 3)
    drawer = InstallOutputDrawer.output(drawer, run(1), 2, "five\n")
    assert drawer.first_id == 4
    assert drawer.selected == 4
  end

  test "keeps at most 10,000 lines" do
    text = Enum.map_join(1..10_005, &"#{&1}\n")
    drawer = InstallOutputDrawer.new(:minga_org, 1, run(1), 0, text, max_bytes: 1_000_000)
    assert drawer.count == 10_000
    assert drawer.first_id == 6
    assert InstallOutputDrawer.last_id(drawer) == 10_005
  end

  test "a failure marks and selects the line that carries the reason, and stops following" do
    drawer =
      :minga_knowledge_graph
      |> InstallOutputDrawer.new(1, run(1), 0, @output)
      |> InstallOutputDrawer.failed(
        "** (Mix) httpc request failed: {:failed_connect, repo.hex.pm:443, :timeout}"
      )

    assert drawer.marked == 4
    assert drawer.selected == 4
    refute drawer.follow?
    assert InstallOutputDrawer.failed?(drawer)
  end

  test "a reason no line carries marks the last line that is not blank" do
    drawer =
      :minga_knowledge_graph
      |> InstallOutputDrawer.new(1, run(1), 0, @output)
      |> InstallOutputDrawer.failed("repo.hex.pm did not answer.")

    assert drawer.marked == 4
  end

  test "moving starts from the newest line, stays within the lines, and stops following" do
    drawer = InstallOutputDrawer.new(:minga_org, 1, run(1), 0, "a\nb\nc\n")

    moved = InstallOutputDrawer.move(drawer, :previous)
    assert moved.selected == 2
    refute moved.follow?
    assert InstallOutputDrawer.move(moved, :next).selected == 3

    assert drawer
           |> InstallOutputDrawer.move(:next)
           |> InstallOutputDrawer.move(:next)
           |> Map.get(:selected) == 3

    assert InstallOutputDrawer.select(drawer, 1).selected == 1
    assert InstallOutputDrawer.select(drawer, 9) == drawer
    assert InstallOutputDrawer.line(drawer, 2) == "b"
  end

  test "a new run clears the lines, the mark and the selection and follows again" do
    drawer =
      :minga_knowledge_graph
      |> InstallOutputDrawer.new(1, run(1), 0, @output)
      |> InstallOutputDrawer.failed("** (Mix) httpc request failed")
      |> InstallOutputDrawer.restart(2, run(2))

    assert {drawer.offer, drawer.run, drawer.count, drawer.first_id} == {2, run(2), 0, 1}
    assert {drawer.marked, drawer.selected, drawer.follow?} == {nil, nil, true}
    refute InstallOutputDrawer.failed?(drawer)
  end

  test "a failed run with no output is failed with no line to mark" do
    drawer =
      :minga_org
      |> InstallOutputDrawer.new(1, run(1), 0, "")
      |> InstallOutputDrawer.failed("repo.hex.pm did not answer.")

    assert InstallOutputDrawer.failed?(drawer)
    assert drawer.marked == nil
  end
end
