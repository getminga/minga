Code.require_file("../../../scripts/drive/load.exs", __DIR__)

defmodule Drive.RunnerTest do
  use ExUnit.Case, async: true

  alias Drive.{Assertions, Runner}
  @behaviour Runner

  @tag :tmp_dir
  @tag :profile
  test "parsing ignores blank and comment lines without renumbering actions or stripping hash characters",
       %{tmp_dir: dir} do
    path =
      script(
        dir,
        "# a launcher\r\n \r\n {\"action\":\"launch\"}\r\n\t# input\r\n\r\n{\"action\":\"text\",\"text\":\"# café\"}\r\n"
      )

    assert Runner.parse!(path) == [
             {3, %{"action" => "launch"}},
             {6, %{"action" => "text", "text" => "# café"}}
           ]
  end

  @tag :tmp_dir
  test "parse errors identify the physical line and require exactly one initial launch", %{
    tmp_dir: dir
  } do
    for {source, suffix} <- [
          {"# only comments\n", ": the first action is launch"},
          {~s({"action":"quit"}), ": the first action is launch"},
          {~s({"action":"launch"}\n{"action":"launch"}), ": launch appears once"},
          {"# a\n\n [\n", ":3: not JSON:"},
          {"# a\n\n []\n", ~s(:3: each line is an object with an "action")},
          {"# a\n\n {\"action\":false}\n", ~s(:3: each line is an object with an "action")}
        ] do
      path = script(dir, source)
      error = assert_raise ArgumentError, fn -> Runner.parse!(path) end
      assert String.starts_with?(Exception.message(error), path <> suffix)
    end
  end

  @tag :tmp_dir
  @tag :profile
  test "a bad launch field is reported on the launch line", %{tmp_dir: dir} do
    path = script(dir, "\n# setup\n" <> ~s({"action":"launch","open":"../outside"}))
    error = assert_raise ArgumentError, fn -> Runner.parse!(path) end
    assert String.starts_with?(Exception.message(error), "#{path}:3: launch:")
  end

  test "a parked instance stays behind as the person switches apps or no app is frontmost" do
    assert Assertions.stays_behind(placement()) == nil
    assert Assertions.stays_behind(placement(%{"frontmost" => %{"pid" => 8}})) == nil
    assert Assertions.stays_behind(placement(%{"frontmost" => nil})) == nil

    assert Assertions.stays_behind(
             placement(%{"windows" => [window(%{"onScreenFraction" => 0.1})]})
           ) == nil
  end

  test "active, activatable, frontmost, and failed placement reports explain why they cannot prove parking" do
    assert Assertions.stays_behind(placement(%{"active" => true})) ==
             "the instance is the active app"

    assert Assertions.stays_behind(placement(%{"activationPolicy" => "0"})) =~ "can become active"

    assert Assertions.stays_behind(placement(%{"frontmost" => %{"pid" => 50}})) ==
             "the instance is the frontmost app"

    assert Assertions.stays_behind(Map.delete(placement(), "windows")) =~ "shows no window"
    assert Assertions.stays_behind(placement(%{"windows" => []})) =~ "shows no window"

    assert Assertions.stays_behind(%{"ok" => false, "error" => "unknown action placement"}) ==
             "placement failed: unknown action placement"
  end

  test "every window must be parked, behind the frontmost app, and non-key" do
    visible =
      window(%{"number" => 4, "onScreenFraction" => 0.5, "frame" => [400, 200, 1100, 760]})

    assert Assertions.stays_behind(placement(%{"windows" => [window(), visible]})) ==
             "50% of window 4 (SwiftUI.AppKitWindow) is on a screen, at [400, 200, 1100, 760]"

    assert Assertions.stays_behind(
             placement(%{"windows" => [window(%{"inFrontOfFrontmost" => true})]})
           ) =~
             "is in front of a window of the frontmost app"

    assert Assertions.stays_behind(placement(%{"windows" => [window(%{"key" => true})]})) =~
             "is the key window"
  end

  @tag :tmp_dir
  test "live placement, responder and exit assertions work without captures, including after quit",
       %{tmp_dir: dir} do
    driver =
      start_driver(%{
        "placement" => [placement()],
        "captureSummary" => [%{"ok" => true, "focus" => %{"committedResponder" => "pickerQuery"}}],
        "quit" => [%{"ok" => true}]
      })

    checks = [
      {2, assertion("staysBehind")},
      {4, Map.put(assertion("focus.committedResponder"), "value", "pickerQuery")},
      {5, %{"action" => "quit"}},
      {7, assertion("exited")}
    ]

    assert play(driver, dir, checks) == %{assertions: 3, passed: 3, failures: []}

    assert requests(driver) ==
             Enum.map(["placement", "captureSummary", "quit"], &%{"action" => &1})

    assert Enum.map(notes(driver), & &1["problem"]) == [nil, nil, nil]
  end

  @tag :tmp_dir
  test "failed live checks are recorded with their line and message without skipping later assertions",
       %{tmp_dir: dir} do
    for exit <- ["the app exited with status 3", "the app is still running 0 s later"] do
      driver = start_driver(%{"placement" => [placement()]}, exit)
      exited = Map.put(assertion("exited"), "message", "Discard closes the app")

      assert play(driver, dir, [{8, exited}, {10, assertion("staysBehind")}]) == %{
               assertions: 2,
               passed: 1,
               failures: ["scenario:8: assert exited: #{exit} (Discard closes the app)"]
             }

      assert notes(driver) == [
               %{"assert" => exited, "problem" => exit},
               %{"assert" => assertion("staysBehind"), "problem" => nil}
             ]
    end
  end

  @tag :tmp_dir
  test "capture expectations recheck changing frames and leave their final evidence available", %{
    tmp_dir: dir
  } do
    driver = start_driver(%{"capture" => [capture(2), capture(4)]})
    rule = %{"that" => "topLine", "value" => 4}
    next = Map.merge(assertion("topLine"), %{"capture" => "capture-9", "value" => 4})

    assert play(driver, dir, [
             {9, %{"action" => "capture", "expect" => [rule]}},
             {11, next}
           ]) == %{assertions: 2, passed: 2, failures: []}

    # One bad observation and at least two matching observations, not a single-frame pass.
    assert [_, _, _ | _] = requests(driver)

    assert Enum.uniq(requests(driver)) == [
             %{"action" => "capture", "path" => Path.join(dir, "capture-9")}
           ]

    assert notes(driver) == [
             %{"assert" => Map.put(rule, "capture", "capture-9"), "problem" => nil},
             %{"assert" => next, "problem" => nil}
           ]
  end

  @tag :tmp_dir
  test "timed-out capture expectations distinguish instability from mismatch and stop playback",
       %{tmp_dir: dir} do
    for {line, failure, passed, problem} <- [
          {4, "capture stable did not stay matched", 1, nil},
          {2, "capture stable never matched topLine: topLine is 2, expected == 4", 0,
           "topLine is 2, expected == 4"}
        ] do
      driver = start_driver(%{"capture" => [capture(line)]})
      rule = %{"that" => "topLine", "value" => 4}

      assert play(
               driver,
               dir,
               [
                 {12, %{"action" => "capture", "name" => "stable", "expect" => [rule]}},
                 {14, %{"action" => "quit"}}
               ],
               timeout_ms: 0
             ) == %{
               assertions: 1,
               passed: passed,
               failures: ["scenario:12: #{failure}"]
             }

      assert requests(driver) == [%{"action" => "capture", "path" => Path.join(dir, "stable")}]

      assert notes(driver) == [
               %{"assert" => Map.put(rule, "capture", "stable"), "problem" => problem}
             ]
    end
  end

  @tag :tmp_dir
  test "a rejected driver action stops playback, but quit itself can be followed by another action",
       %{tmp_dir: dir} do
    driver =
      start_driver(%{
        "quit" => [%{"ok" => true}],
        "key" => [%{"ok" => false, "error" => "no key window"}]
      })

    assert play(driver, dir, [
             {2, %{"action" => "quit"}},
             {6, %{"action" => "key", "keys" => "<Esc>"}},
             {7, assertion("exited")}
           ]) == %{assertions: 0, passed: 0, failures: ["scenario:6: key failed: no key window"]}

    assert requests(driver) == [%{"action" => "quit"}, %{"action" => "key", "keys" => "<Esc>"}]
  end

  test "row checks respect clipped wraps, fold summaries, non-file rows and a trailing blank line" do
    rows = [
      row(0, "tail", "wrapContinuation"),
      row(1, " a "),
      row(88, "ignore me", "virtualLine"),
      row(1, "β", "wrapContinuation"),
      row(2, "fold me (6 lines)", "foldStart"),
      row(99, "ignore me", "block"),
      row(3, "")
    ]

    file_lines = {"prefix tail", "a\u00A0β", "fold me", ""}

    pane = %{
      "rows" => rows,
      "viewport" => %{"rows" => 7, "totalVisualRows" => 9},
      "bottomRank" => 8
    }

    for that <- ~w(rowsMatchFile fillsViewport showsLastLine showsEnd),
        do: assert(pane_problem(that, pane, file_lines) == nil)

    assert pane_problem("rowsMatchFile", put_in(pane["rows"], [row(3, "not blank")]), file_lines) =~
             "line 3"

    assert pane_problem("rowsMatchFile", put_in(pane["rows"], [row(2, "")]), file_lines) =~
             "line 2"

    assert pane_problem("rowsMatchFile", put_in(pane["rows"], [row(2, "fold")]), file_lines) ==
             nil

    assert pane_problem("rowsMatchFile", put_in(pane["rows"], [row(4, "")]), file_lines) ==
             "row 0 names line 4, past the file's 4 lines"

    shorter = put_in(pane["rows"], Enum.drop(rows, -1))
    assert pane_problem("fillsViewport", shorter, file_lines) == "the pane shows 6 rows of its 7"
    assert pane_problem("showsLastLine", shorter, file_lines) =~ "line 3 is not shown"

    assert pane_problem("showsEnd", put_in(pane["bottomRank"], 7), file_lines) ==
             "the bottom row is visual row 7, the last is 8"
  end

  @tag :tmp_dir
  test "grid references and accessibility assertions read captured metadata, not a fresh frame",
       %{tmp_dir: dir} do
    File.write!(
      Path.join(dir, "before.json"),
      JSON.encode!(%{"grid" => %{"cols" => 80}, "elements" => []})
    )

    elements = [
      %{"role" => "AXStaticText", "frame" => [12.0]},
      %{"role" => "AXButton", "frame" => [48]}
    ]

    File.write!(
      Path.join(dir, "after.json"),
      JSON.encode!(%{"grid" => %{"cols" => 60}, "elements" => elements})
    )

    captures = %{"before" => %{"active" => %{}}, "after" => %{"active" => %{}}}

    grid = %{
      "capture" => "after",
      "that" => "grid.cols",
      "value" => "$before.grid.cols",
      "plus" => -20
    }

    ax = %{
      "capture" => "after",
      "that" => "accessibilityElement",
      "value" => %{"role" => "AXStaticText", "frame.0" => 12}
    }

    assert {nil, captures} = Assertions.check(grid, captures, {}, dir)
    assert {nil, _} = Assertions.check(ax, captures, {}, dir)
    assert {problem, _} = Assertions.check(Map.put(ax, "op", "!="), captures, {}, dir)
    assert problem =~ "is present"

    cross_element = put_in(ax["value"]["frame.0"], 48)
    assert {problem, _} = Assertions.check(cross_element, captures, {}, dir)
    assert problem =~ "is absent"
    assert {nil, _} = Assertions.check(Map.put(cross_element, "op", "!="), captures, {}, dir)
  end

  @tag :tmp_dir
  test "accessibilityElement supports substring, prefix, and numeric bound predicates", %{
    tmp_dir: dir
  } do
    elements = [
      %{
        "role" => "AXTextArea",
        "label" => "a.ex, pane 1",
        "identifier" => "minga.editor.1.1.42",
        "value" => "line 01\nline 02",
        "frame" => [0.0, 32.0, 548.0, 700.0]
      }
    ]

    File.write!(
      Path.join(dir, "panes.json"),
      JSON.encode!(%{"grid" => %{"cols" => 120}, "elements" => elements})
    )

    captures = %{"panes" => %{"active" => %{}}}

    check = fn expected, op ->
      Assertions.check(
        %{
          "capture" => "panes",
          "that" => "accessibilityElement",
          "op" => op,
          "value" => expected
        },
        captures,
        {},
        dir
      )
      |> elem(0)
    end

    assert check.(
             %{
               "role" => "AXTextArea",
               "identifier" => %{"prefix" => "minga.editor.1.1."},
               "value" => %{"contains" => "line 02"},
               "frame.0" => %{"gte" => 0},
               "frame.2" => %{"gt" => 400, "lt" => 600}
             },
             "=="
           ) == nil

    assert check.(
             %{
               "role" => "AXTextArea",
               "frame.2" => %{"gt" => 400, "lt" => 500}
             },
             "=="
           ) =~ "is absent"

    assert check.(
             %{
               "role" => "AXTextArea",
               "label" => "a.ex, pane 1",
               "value" => %{"contains" => "line 99"}
             },
             "!="
           ) == nil

    assert check.(
             %{
               "role" => "AXTextArea",
               "frame.2" => %{"lte" => 548.0}
             },
             "=="
           ) == nil

    assert check.(
             %{
               "role" => "AXTextArea",
               "frame.2" => %{"lt" => 500}
             },
             "=="
           ) =~ "is absent"
  end

  test "capture comparisons support nested and top-level fields and reject incomparable ordering" do
    after_capture = %{
      "windows" => [%{"kind" => "sheet"}],
      "active" => %{"committed" => %{"visible" => [nil, 11]}}
    }

    before_capture = %{"active" => %{"committed" => %{"visible" => [nil, 9]}}}
    snapshots = %{"after" => after_capture, "before.resize" => before_capture}
    action = %{"capture" => "after", "that" => "committed.visible.1", "op" => "<=", "plus" => 2}

    assert Assertions.compare_capture_values(
             action,
             snapshots,
             {"before.resize", "committed.visible.1"}
           ) ==
             %{"actual" => 11, "expected" => 11, "op" => "<="}

    assert Assertions.compare_capture_values(
             action,
             snapshots,
             {"missing", "committed.visible.1"}
           ) ==
             %{"problem" => "no capture named 'missing'"}

    assert Assertions.compare_capture_values(
             action,
             snapshots,
             {"before.resize", "committed.visible.2"}
           ) ==
             %{"problem" => "no field 'committed.visible.2'"}

    assert Assertions.compare_capture_values(Map.put(action, "value", "eleven"), snapshots) ==
             %{"problem" => "committed.visible.1: cannot add plus 2 to 'eleven'"}

    text = action |> Map.delete("plus") |> Map.put("value", "eleven")

    assert Assertions.compare_capture_values(text, snapshots) ==
             %{
               "problem" => "committed.visible.1 is 11, which cannot be compared with <= 'eleven'"
             }

    assert Assertions.compare_capture_values(
             %{"capture" => "after", "that" => "windows", "value" => []},
             snapshots
           ) == %{
             "actual" => [%{"kind" => "sheet"}],
             "expected" => [],
             "op" => "==",
             "problem" => "windows is [{'kind': 'sheet'}], expected == []"
           }
  end

  defp placement(changes \\ %{}) do
    Map.merge(
      %{
        "ok" => true,
        "pid" => 50,
        "active" => false,
        "activationPolicy" => "prohibited",
        "frontmost" => %{"pid" => 7},
        "frontmostAtLaunch" => %{"pid" => 7},
        "windows" => [window()]
      },
      changes
    )
  end

  defp window(changes \\ %{}) do
    Map.merge(
      %{
        "number" => 3,
        "class" => "SwiftUI.AppKitWindow",
        "frame" => [3032, -728, 1100, 760],
        "onScreenFraction" => 0.0015,
        "key" => false,
        "inFrontOfFrontmost" => false
      },
      changes
    )
  end

  defp pane_problem(that, pane, file_lines) do
    {problem, _} =
      Assertions.check(
        %{"capture" => "view", "that" => that},
        %{"view" => %{"active" => pane}},
        file_lines,
        "."
      )

    problem
  end

  defp row(line, text, kind \\ "normal"), do: %{"line" => line, "text" => text, "kind" => kind}
  defp assertion(that), do: %{"action" => "assert", "that" => that}
  defp capture(line), do: %{"ok" => true, "editor" => %{"active" => %{"topLine" => line}}}

  defp script(dir, source) do
    path = Path.join(dir, "script.jsonl")
    File.write!(path, source)
    path
  end

  defp play(driver, dir, actions, opts \\ []) do
    Runner.play("scenario", actions, %{
      instance: driver,
      driver: __MODULE__,
      out: dir,
      file_lines: {},
      timeout_ms: Keyword.get(opts, :timeout_ms, 2_000)
    })
  end

  defp start_driver(replies, exit \\ nil) do
    start_supervised!(
      {Agent, fn -> %{replies: replies, exit: exit, requests: [], notes: []} end},
      id: make_ref()
    )
  end

  defp requests(driver), do: Agent.get(driver, &Enum.reverse(&1.requests))
  defp notes(driver), do: Agent.get(driver, &Enum.reverse(&1.notes))

  @impl true
  @spec request(pid(), map()) :: map()
  def request(driver, action) do
    Agent.get_and_update(driver, fn state ->
      kind = Map.fetch!(action, "action")
      [reply | later] = Map.fetch!(state.replies, kind)
      replies = if later == [], do: state.replies, else: Map.put(state.replies, kind, later)
      {reply, %{state | replies: replies, requests: [action | state.requests]}}
    end)
  end

  @impl true
  @spec note(pid(), map()) :: :ok
  def note(driver, entry), do: Agent.update(driver, &%{&1 | notes: [entry | &1.notes]})

  @impl true
  @spec exited(pid()) :: String.t() | nil
  def exited(driver), do: Agent.get(driver, & &1.exit)
end
