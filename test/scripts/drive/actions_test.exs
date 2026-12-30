Code.require_file("../../../scripts/drive/load.exs", __DIR__)

defmodule Drive.ActionsTest do
  use ExUnit.Case, async: true

  alias Drive.Actions

  describe "argument schemas" do
    @describetag :action_schema

    test "reject invalid fields and identify their paths" do
      instance = %{"instance" => "1"}

      for {tool, arguments, error} <- [
            {"launch", %{"width" => true, "height" => 100}, "arguments.width: expected number"},
            {"launch", %{"files" => %{"invalid.ex" => 42}},
             "arguments.files.invalid.ex: expected string"},
            {"launch", %{"agent" => %{}}, "arguments.agent: expected array or string"},
            {"list_targets", %{}, "arguments: missing required field 'instance'"},
            {"scroll", Map.put(instance, "lines", 1.5), "arguments.lines: expected integer"},
            {"capture", Map.put(instance, "format", "unknown"),
             "arguments.format: expected one of ['full', 'summary']"},
            {"drag", Map.put(instance, "from", %{"x" => "10", "y" => 3}),
             "arguments.from.x: expected number"},
            {"click", Map.put(instance, "count", 4), "arguments.count: must be at most 3"},
            {"hover", Map.put(instance, "modifiers", [false]),
             "arguments.modifiers[0]: expected string"},
            {"select", Map.put(instance, "targets", ["file", "file"]),
             "arguments.targets: items must be unique"},
            {"select", Map.put(instance, "targets", []),
             "arguments.targets: must have at least 1 items"},
            {"select", Map.put(instance, "targets", Enum.map(1..129, &Integer.to_string/1)),
             "arguments.targets: must have at most 128 items"},
            {"quit", %{"instance" => 1}, "arguments.instance: expected string"},
            {"launch", [], "arguments must be an object"}
          ] do
        assert_raise ArgumentError, error, fn -> Actions.validate!(tool, arguments) end
      end
    end

    test "the advertised drag tool accepts integral JSON numbers and partial relative offsets" do
      assert %{"inputSchema" => %{"required" => required}} =
               Enum.find(Actions.tools(), &(&1["name"] == "drag"))

      assert "from" in required

      assert :ok =
               Actions.validate!("drag", %{
                 "instance" => "1",
                 "from" => %{"target" => "editor/divider:vertical"},
                 "by" => %{"dx" => -200},
                 "steps" => 4.0
               })
    end

    test "valid optional fields do not exclude ad hoc actions or launch agent turns" do
      assert :ok =
               Actions.validate!("select", %{"instance" => "1", "targets" => ["first", "second"]})

      assert :ok =
               Actions.validate!("act", %{
                 "instance" => "1",
                 "action" => %{"action" => "wheel", "delta" => 3}
               })

      assert :ok = Actions.validate!("launch", %{"agent" => [%{"reply" => "done"}]})
      assert :ok = Actions.validate!("launch", %{"agent" => "fixtures/agent.json"})
    end
  end

  describe "input actions" do
    test "drag forwards its relative endpoint and options, then waits for the frame" do
      drag = %{
        "from" => %{"target" => "editor/divider:vertical"},
        "by" => %{"dx" => -200},
        "modifiers" => ["shift"],
        "steps" => 4
      }

      request = fn
        _instance, %{"action" => "drag"} = action ->
          assert action == Map.put(drag, "action", "drag")
          send(self(), :drag_sent)
          %{"ok" => true}

        _instance, %{"action" => "waitFrame"} ->
          assert_received :drag_sent
          %{"ok" => true, "frameSeq" => 11}
      end

      assert %{"isError" => false, "structuredContent" => %{"settled" => %{"frameSeq" => 11}}} =
               run_action("drag", drag, request)
    end

    test "drag with settle false sends just the drag and keeps an absolute release endpoint" do
      drag = %{"from" => %{"x" => 10, "y" => 20}, "to" => %{"row" => 2, "col" => 3}}

      request = fn _instance, action ->
        assert action == Map.put(drag, "action", "drag")
        %{"ok" => true, "frameSeq" => 11}
      end

      assert %{"isError" => false, "structuredContent" => %{"frameSeq" => 11} = reply} =
               run_action("drag", Map.put(drag, "settle", false), request)

      refute Map.has_key?(reply, "settled")
    end

    test "failed target actions tell the caller to refresh targets without waiting for a frame" do
      for error <- [
            "no target named editor/divider",
            "the button is covered at its centre by a sheet"
          ] do
        request = fn _instance, %{"action" => "click"} -> %{"ok" => false, "error" => error} end

        assert %{"isError" => true, "content" => [%{"text" => text}]} =
                 run_action("click", %{"target" => "editor/divider"}, request)

        assert text ==
                 error <>
                   ". No input was sent. Refresh list_targets without all for the names you can use now."
      end
    end

    test "an action that cannot settle reports that the input already went through" do
      request = fn
        _instance, %{"action" => "hover"} -> %{"ok" => true}
        _instance, %{"action" => "waitFrame"} -> %{"ok" => false, "error" => "timed out"}
      end

      assert %{
               "isError" => true,
               "content" => [
                 %{"text" => "the action was sent, but the editor did not settle: timed out"}
               ]
             } = run_action("hover", %{"x" => 10, "y" => 20}, request)
    end

    test "act cannot bypass dedicated lifecycle and assertion tools" do
      for {kind, error} <- [
            {"quit", "use the quit tool for quit"},
            {"launch", "use the launch tool for launch"},
            {"capture", "use the capture tool for capture"},
            {"assert", "use expect to check a capture or background placement"}
          ] do
        assert %{"isError" => true, "content" => [%{"text" => ^error}]} =
                 run_action("act", %{"action" => %{"action" => kind}}, &unexpected_request/2)
      end
    end
  end

  describe "target discovery" do
    test "a frontmost sheet without reachable controls adds a warning without losing an existing one" do
      reply = %{
        "ok" => true,
        "warning" => "Existing warning.",
        "windows" => [%{"kind" => "sheet"}],
        "nativeTargets" => [],
        "targets" => [%{"surface" => "sheet", "unreachable" => true}]
      }

      request = fn _instance, %{"action" => "targets", "all" => true} -> reply end

      assert %{"isError" => false, "structuredContent" => %{"warning" => warning}} =
               run_action("list_targets", %{"all" => true}, request)

      assert warning ==
               "Existing warning.\nThe open sheet is blocking editor targets but exposes no reachable named controls."
    end
  end

  describe "presented state and capture evidence" do
    @describetag :tmp_dir
    @describetag :action_evidence

    setup %{tmp_dir: directory} do
      sequence = :atomics.new(1, [])
      driven = driven_instance(Path.join(directory, "mcp-a/instance-1"), sequence)
      %{driven: driven, sequence: sequence}
    end

    test "an open sheet mismatch returns a failed verdict, not a tool error", %{driven: driven} do
      assert %{
               "passed" => false,
               "actual" => [%{"kind" => "sheet"}],
               "expected" => [],
               "evidence" => %{"frameSeq" => 10}
             } = verdict(driven, %{"that" => "windows", "value" => []})
    end

    test "live comparisons against an earlier named capture use the earlier pane width", %{
      driven: driven
    } do
      assert %{
               "isError" => false,
               "content" => [
                 %{"type" => "image", "mimeType" => "image/png", "data" => image},
                 %{"type" => "text", "text" => text}
               ],
               "structuredContent" =>
                 %{"editor" => %{"active" => %{"viewport" => %{"cols" => 80}}}, "files" => files} =
                   capture
             } = tool(driven, "capture", %{"name" => "before.resize"})

      assert Base.decode64!(image) == File.read!(files["png"])
      assert JSON.decode!(text) == capture

      args = %{
        "that" => "viewport.cols",
        "op" => "<=",
        "baseline" => "before.resize",
        "plus" => -20
      }

      show(driven, "report.ex", 61, 11)
      assert %{"passed" => false, "actual" => 61, "expected" => 60} = verdict(driven, args)

      show(driven, "report.ex", 60, 12)

      assert %{
               "passed" => true,
               "actual" => 60,
               "evidence" => %{
                 "frameSeq" => 12,
                 "baseline" => %{"name" => "before.resize", "frameSeq" => 10, "json" => json}
               }
             } = verdict(driven, args)

      assert json == files["json"]
    end

    test "named snapshots are local to an instance even when it shares a server", context do
      %{driven: driven, sequence: sequence, tmp_dir: directory} = context
      assert %{"isError" => false} = tool(driven, "capture", %{"name" => "before"})
      other = driven_instance(Path.join(directory, "mcp-a/instance-2"), sequence)

      assert %{"isError" => true, "content" => [%{"text" => text}]} =
               tool(other, "expect", %{
                 "capture" => "before",
                 "that" => "buffer",
                 "value" => "report.ex"
               })

      assert text =~ "in this instance"
    end

    test "an automatic capture does not overwrite a colliding named capture", %{driven: driven} do
      assert %{"isError" => false} = tool(driven, "capture", %{"name" => "capture-2"})
      show(driven, "different.ex", 80, 11)

      assert %{"isError" => false, "structuredContent" => %{"files" => %{"json" => auto}}} =
               tool(driven, "capture", %{})

      assert %{
               "passed" => true,
               "actual" => actual,
               "evidence" => %{"capture" => %{"json" => named}}
             } =
               verdict(driven, %{
                 "capture" => "capture-2",
                 "that" => "buffer",
                 "value" => "report.ex"
               })

      assert auto != named

      assert %{"editor" => %{"active" => %{"buffer" => ^actual}}} =
               JSON.decode!(File.read!(named))
    end

    test "automatic names advance across instances of the same server", context do
      %{driven: driven, sequence: sequence, tmp_dir: directory} = context
      other = driven_instance(Path.join(directory, "mcp-a/instance-2"), sequence)

      assert %{"structuredContent" => %{"files" => %{"json" => first}}} =
               tool(driven, "capture", %{})

      assert %{"structuredContent" => %{"files" => %{"json" => second}}} =
               tool(other, "capture", %{})

      assert Path.basename(first) == "capture-1.json"
      assert Path.basename(second) == "capture-2.json"
    end

    test "incomparable values return a tool error", %{driven: driven} do
      assert %{"isError" => true, "content" => [%{"text" => text}]} =
               tool(driven, "expect", %{
                 "that" => "viewport.cols",
                 "op" => "<=",
                 "value" => "not a width"
               })

      assert text =~ "cannot be compared"
    end

    test "separate server output directories preserve evidence for the same instance and capture names",
         context do
      %{driven: driven, tmp_dir: directory} = context
      assert %{"isError" => false} = tool(driven, "capture", %{"name" => "before"})

      assert %{"passed" => true, "evidence" => %{"capture" => %{"json" => first}}} =
               verdict(driven, %{
                 "capture" => "before",
                 "that" => "buffer",
                 "value" => "report.ex"
               })

      other = driven_instance(Path.join(directory, "mcp-b/instance-1"), :atomics.new(1, []))
      show(other, "other.ex", 80, 11)

      assert %{"isError" => false, "structuredContent" => %{"files" => %{"json" => second}}} =
               tool(other, "capture", %{"name" => "before"})

      assert first != second

      assert %{"editor" => %{"active" => %{"buffer" => "report.ex"}}} =
               JSON.decode!(File.read!(first))

      assert %{"editor" => %{"active" => %{"buffer" => "other.ex"}}} =
               JSON.decode!(File.read!(second))
    end

    test "summary captures return in-memory state without writing evidence", %{driven: driven} do
      assert %{
               "isError" => false,
               "content" => [%{"type" => "text"}],
               "structuredContent" => %{"editor" => %{"frameSeq" => 10}}
             } = tool(driven, "capture", %{"format" => "summary"})

      assert File.ls!(driven.out) == []

      assert %{
               "isError" => true,
               "content" => [%{"text" => "name is only available for full captures"}]
             } =
               tool(driven, "capture", %{"format" => "summary", "name" => "before"})
    end
  end

  test "staysBehind reports live placement without comparing a capture" do
    placement = %{"ok" => true, "active" => true}
    request = fn _instance, %{"action" => "placement"} -> placement end

    assert %{
             "isError" => false,
             "structuredContent" => %{
               "passed" => false,
               "actual" => false,
               "expected" => true,
               "problem" => "the instance is the active app",
               "evidence" => %{"placement" => ^placement}
             }
           } = run_action("expect", %{"that" => "staysBehind"}, request)

    assert %{"isError" => true, "content" => [%{"text" => text}]} =
             run_action(
               "expect",
               %{"that" => "staysBehind", "value" => nil},
               &unexpected_request/2
             )

    assert text =~ "takes no comparison arguments"
  end

  defp run_action(name, arguments, request) do
    arguments = Map.put(arguments, "instance", "1")
    :ok = Actions.validate!(name, arguments)
    Actions.call(name, arguments, self(), "", self(), request)
  end

  defp unexpected_request(_instance, request),
    do: flunk("unexpected driver request #{inspect(request)}")

  defp driven_instance(out, sequence) do
    File.mkdir_p!(out)
    editor = start_supervised!({Agent, fn -> nil end}, id: {:editor, out})

    evidence =
      start_supervised!({Agent, fn -> %{capture_sequence: sequence} end}, id: {:evidence, out})

    driven = %{editor: editor, evidence: evidence, out: out}
    show(driven, "report.ex", 80, 10)
    driven
  end

  defp show(driven, buffer, cols, frame) do
    capture = %{
      "editor" => %{
        "frameSeq" => frame,
        "active" => %{"buffer" => buffer, "viewport" => %{"cols" => cols}}
      },
      "windows" => [%{"kind" => "sheet"}]
    }

    Agent.update(driven.editor, fn _old -> capture end)
  end

  defp driver_request(editor, %{"action" => "captureSummary"}) do
    editor |> Agent.get(& &1) |> Map.put("ok", true)
  end

  defp driver_request(editor, %{"action" => "capture", "path" => path}) do
    png = path <> ".png"
    metadata = path <> ".json"
    File.write!(png, "capture bytes")
    File.write!(metadata, editor |> Agent.get(& &1) |> JSON.encode!())
    %{"ok" => true, "png" => png, "json" => metadata}
  end

  defp tool(driven, name, arguments) do
    arguments = Map.put(arguments, "instance", "1")
    :ok = Actions.validate!(name, arguments)
    Actions.call(name, arguments, driven.editor, driven.out, driven.evidence, &driver_request/2)
  end

  defp verdict(driven, args) do
    assert %{"isError" => false, "structuredContent" => verdict} = tool(driven, "expect", args)
    verdict
  end
end
