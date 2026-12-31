Code.require_file("../../../bench/target_discovery/load.exs", __DIR__)

defmodule Drive.TargetDiscoveryTest do
  # The stdio contract tests spawn the real driver and an isolated relay subprocess.
  use ExUnit.Case, async: false

  alias Drive.TargetDiscovery.{Client, Command, Evaluator, Manifest, Proxy, Runner}
  alias Minga.MCP.Protocol

  @root Path.expand("../../..", __DIR__)
  @script Path.join(@root, "bench/target_discovery.exs")
  @protocol Path.join(@root, "lib/mcp/protocol.ex")
  @client_info %{"name" => "target-discovery-test", "version" => "1"}
  @server_info %{"name" => "minga-drive", "version" => "1"}
  @moduletag timeout: 35_000
  @reply_timeout 30_000
  @pressure_bytes 4 * 1024 * 1024
  @controlled_upstream """
  alias Minga.MCP.Protocol
  [port] = System.argv()
  {:ok, control} = :gen_tcp.connect({127, 0, 0, 1}, String.to_integer(port), [:binary, active: false])
  info = %{"name" => "controlled-drive", "version" => "1"}
  reply = fn id, value -> IO.puts(JSON.encode!(Protocol.result(id, value, info))) end
  instances = fn values -> %{"isError" => false, "structuredContent" => %{"instances" => values}} end

  Enum.reduce(IO.stream(:stdio, :line), :ready, fn line, state ->
    case {JSON.decode!(line), state} do
      {%{"id" => id, "method" => "server/discover"}, :ready} ->
        reply.(id, %{"supportedVersions" => [Protocol.version()]})
        :ready

      {%{"id" => id, "method" => "tools/list"}, :ready} ->
        reply.(id, %{"tools" => [%{"name" => "list_instances"}]})
        :ready

      {%{"id" => id, "method" => "tools/call"}, :ready} ->
        :ok = :gen_tcp.send(control, "started\\n")
        {:running, id}

      {%{"id" => id, "method" => "tools/call", "params" => %{"name" => "list_targets"}}, {:running, _} = running} ->
        target = %{"name" => "filetree/row:large", "label" => String.duplicate("x", #{@pressure_bytes})}
        reply.(id, %{"isError" => false, "content" => [], "structuredContent" => %{"targets" => [target]}})
        running

      {%{"method" => "notifications/cancelled", "params" => %{"requestId" => id}}, {:running, id}} ->
        :ok = :gen_tcp.send(control, "cancelled\\n")
        {:cancelled, id}

      {%{"id" => id, "method" => "tools/call"}, {:cancelled, old_id}} when id != old_id ->
        # Deliver an old result after cancellation, before the new result for the reused client ID.
        reply.(old_id, instances.([%{"instance" => "late", "running" => true}]))
        reply.(id, instances.([]))
        :finished
    end
  end)
  """

  test "fixture plans stop at the verified start, including the native command palette setup" do
    assert Evaluator.cases(false) == ~w(file_tree open_sheet divider)
    assert Evaluator.cases(true) == ["holdout"]

    for {trial_case, script, sequence} <- [
          {"file_tree", "open_by_target_name", ["<Space>op", 300]},
          {"open_sheet", "open_file_sheet", ["<C-p>", 300, "open_file_dialog<CR>", 500]},
          {"divider", "drag_split_divider", [":vsplit<CR>", 500]},
          {"holdout", "quit_prompt_keys", ["x", nil, "<Space>qq", 400]}
        ] do
      {path, launch, setup, _goal} = Evaluator.fixture(@root, trial_case)
      assert Path.basename(path) == script <> ".jsonl"
      refute Map.has_key?(launch, "action")
      assert Enum.map(setup, &(&1["keys"] || &1["quietMs"])) == sequence
      assert launch["copy"] != %{}

      assert Enum.all?(
               Map.values(launch["copy"]),
               &(Path.type(&1) == :absolute and File.regular?(&1))
             )

      if trial_case == "file_tree", do: assert(launch["open"] == "mix.exs")
      if trial_case == "open_sheet", do: assert("set :editing_model, :cua" in launch["config"])
    end
  end

  test "the native sheet's names stay actionable without exposing filesystem labels or diagnostics" do
    cancel = %{
      "name" => "sheet/button:Cancel",
      "label" => "/home/private",
      "frame" => [0, 1, 2, 3]
    }

    secret = %{"name" => "sheet/row:secret", "label" => "secret", "frame" => [1, 2, 3, 4]}
    unreachable = %{"name" => "sheet/button:Open", "frame" => [1, 2, 3, 4], "unreachable" => true}
    warning = "The open sheet is blocking editor targets but exposes no reachable named controls."

    response = %{
      "result" => %{
        "isError" => false,
        "structuredContent" => %{
          "targets" => [secret, unreachable, cancel],
          "windows" => [%{"kind" => "sheet", "title" => "private"}],
          "warning" => "unblinded reason\n" <> warning
        },
        "content" => [%{"type" => "text", "text" => "private upstream text"}]
      }
    }

    assert %{"structuredContent" => listing, "content" => [%{"text" => text}]} =
             Evaluator.agent_result("list_targets", response, "open_sheet")

    assert listing == %{
             "ok" => true,
             "targets" => [
               %{
                 "name" => "sheet/button:Cancel",
                 "label" => "Cancel",
                 "surface" => "sheet",
                 "role" => "button",
                 "frame" => [0, 1, 2, 3]
               }
             ],
             "windows" => [%{"kind" => "sheet"}],
             "warning" => warning
           }

    assert JSON.decode!(text) == listing

    assert %{
             "isError" => true,
             "content" => [
               %{
                 "text" =>
                   "The native window could not perform that action. Refresh list_targets."
               }
             ]
           } =
             Evaluator.agent_result(
               "click",
               %{"error" => %{"message" => "private supplier error"}},
               "open_sheet"
             )

    assert %{"structuredContent" => %{"ok" => true}} =
             Evaluator.agent_result("click", response, "open_sheet")
  end

  test "input needs the verified instance and an exact previously disclosed target" do
    folder = %{"surface" => "filetree", "role" => "row"}
    returned = %{"filetree/row:lib" => folder, "filetree/row:lib/ledger/report.ex" => folder}
    args = %{"instance" => "1", "target" => "filetree/row:lib/ledger/report.ex"}
    assert Evaluator.rejection("click", args, "1", returned) == nil
    assert Evaluator.named_input?("file_tree", "click", args, returned)

    refute Evaluator.named_input?(
             "file_tree",
             "click",
             %{args | "target" => "filetree/row:lib"},
             returned
           )

    assert Evaluator.rejection("click", args, "2", returned) ==
             "Use the running benchmark instance."

    for args <- [Map.put(args, "x", 0), %{args | "target" => "other"}] do
      assert Evaluator.rejection("click", args, "1", returned) =~ "exact named target"
    end

    drag = %{"instance" => "1", "from" => Map.take(args, ["target"]), "by" => %{"dx" => -180}}
    assert Evaluator.rejection("drag", drag, "1", returned) == nil

    assert Evaluator.rejection("drag", Map.put(drag, "to", %{"x" => 10}), "1", returned) =~
             "either a named destination"
  end

  test "scoring keeps capture proof, enforces named input and budget, and rejects invalid setup overall" do
    start = capture("project_search.ex", ["edited", "old"], [%{"label" => "Quit Minga?"}])
    modified = [%{"label" => "File tab project_search.ex", "value" => "modified"}]
    finish = capture("project_search.ex", ["edited", "new"], modified)
    assert Evaluator.setup_valid?("holdout", start)
    refute Evaluator.setup_valid?("holdout", finish)

    assert {true, %{"unsaved" => true, "edited_row_unchanged" => true} = proof} =
             Evaluator.verdict("holdout", start, finish)

    assert {false, %{"edited_row_unchanged" => false}} =
             Evaluator.verdict("holdout", start, capture("project_search.ex", ["lost"], modified))

    assert {false, %{"unsaved" => false}} =
             Evaluator.verdict("holdout", start, %{finish | "elements" => []})

    assert {false, %{"quit_prompt_open" => true}} =
             Evaluator.verdict("holdout", start, %{
               finish
               | "elements" => modified ++ start["elements"]
             })

    assert {true, %{"captured_goal" => true, "used_named_input" => true, "within_budget" => true}} =
             Evaluator.score(true, proof, 8, true)

    assert {false, %{"captured_goal" => true, "within_budget" => false}} =
             Evaluator.score(true, proof, 9, true)

    assert {false, %{"captured_goal" => true, "used_named_input" => false}} =
             Evaluator.score(true, proof, 8, false)

    assert {false, %{"captured_goal" => false}} = Evaluator.score(false, proof, 8, true)
    assert Runner.metric!(3, 0, 5, true) == "METRIC holdout_success=3"
    assert Runner.metric!(3, 0, 15, false) == "METRIC target_discovery_success=3"

    assert_raise RuntimeError,
                 ~r/No metric emitted: 3 passes across 4 valid trials; 1 trials/,
                 fn -> Runner.metric!(3, 1, 5, true) end
  end

  test "opening the file and dismissing the sheet have different visual verdicts" do
    file_tree = capture("scratch", [], [%{"identifier" => "filetree-row-lib"}])
    active = capture("report.ex", [], [])
    sheet = %{active | "windows" => [%{"kind" => "sheet"}]}

    assert Evaluator.setup_valid?("file_tree", file_tree)
    refute Evaluator.setup_valid?("file_tree", %{file_tree | "elements" => []})

    assert {true, %{"active_buffer" => "report.ex"}} =
             Evaluator.verdict("file_tree", file_tree, active)

    assert Evaluator.setup_valid?("open_sheet", sheet)
    assert {true, %{"modal_open" => false}} = Evaluator.verdict("open_sheet", sheet, active)
    assert {false, %{"modal_open" => true}} = Evaluator.verdict("open_sheet", sheet, sheet)

    assert {false, %{"active_buffer" => "scratch"}} =
             Evaluator.verdict("open_sheet", sheet, file_tree)
  end

  test "scoring uses the actual left pane and rejects a different or vertically aligned pane" do
    start = split_capture(100, 0, 9)
    assert Evaluator.setup_valid?("divider", start)

    assert {true, %{"columns_lost" => 20}} =
             Evaluator.verdict("divider", start, split_capture(80, 0, 9))

    assert {false, %{"columns_lost" => 19}} =
             Evaluator.verdict("divider", start, split_capture(81, 0, 9))

    assert {false, %{"columns_lost" => nil}} =
             Evaluator.verdict("divider", start, split_capture(60, 0, 8))

    refute Evaluator.setup_valid?("divider", split_capture(100, 300, 9))
  end

  test "the manifest freezes evaluator sources, fixtures and agent separately from checkout binaries" do
    Command.with_temp_dir(fn temp ->
      fake_agent = Path.join(temp, "agent")
      File.write!(fake_agent, "agent-binary")
      frozen = Manifest.frozen(@root, fake_agent, "1.0", ["--restricted"])

      assert %{
               "agent_version" => "1.0",
               "agent_flags" => ["--restricted"],
               "trials_per_case" => 5,
               "budget" => 8
             } = frozen

      assert frozen["agent_sha256"] == digest("agent-binary")

      for path <-
            ~w(bench/target_discovery.exs bench/target_discovery/load.exs bench/target_discovery/proxy.exs lib/mcp/protocol.ex lib/mcp/version test/drive/quit_prompt_keys.jsonl test/drive/fixtures/project_search.ex.fixture) do
        assert frozen["sha256"][path] == digest(File.read!(Path.join(@root, path)))
      end

      checkout = Path.join(temp, "checkout")

      server_files = %{
        "scripts/drive/server.exs" => "server",
        "scripts/drive/tools.json" => "tools",
        "lib/mcp/protocol.ex" => "protocol",
        "lib/mcp/version" => "protocol-version"
      }

      binaries = %{
        "scripts/minga-drive" => "driver",
        "macos/DerivedData/Build/Products/Debug/Minga.app/Contents/MacOS/Minga" => "app"
      }

      for {path, contents} <- Map.merge(server_files, binaries) do
        file = Path.join(checkout, path)
        File.mkdir_p!(Path.dirname(file))
        File.write!(file, contents)
      end

      baseline = Path.join(temp, "baseline")
      out = Path.join(temp, "holdout")
      assert :ok = Manifest.write!(baseline, checkout, nil, false, frozen)

      assert_raise ArgumentError, ~r/differ from the baseline/, fn ->
        Manifest.write!(out, checkout, baseline, true, %{frozen | "agent_version" => "different"})
      end

      refute File.exists?(out)
      assert :ok = Manifest.write!(out, checkout, baseline, true, frozen)
      manifest = out |> Path.join("manifest.json") |> File.read!() |> JSON.decode!()

      assert manifest == %{
               "frozen" => frozen,
               "checkout" => checkout,
               "server_sha256" => digest("driver"),
               "server_files_sha256" =>
                 Map.new(server_files, fn {path, contents} -> {path, digest(contents)} end),
               "app_sha256" => digest("app"),
               "holdout" => true
             }

      assert band_permissions(out) == 0o700
    end)
  end

  @tag :relay_integration
  test "the real driver speaks modern MCP through the filtered stdio bridge and failures spend budget" do
    Command.with_temp_dir(fn out ->
      Client.with_driver(@root, out, fn client, discovery, tools ->
        assert Client.call!(client, "list_instances")["instances"] == []
        socket = Path.join(out, "mcp.sock")
        log = Path.join(out, "calls.jsonl")

        {_, summary} =
          Proxy.with_relay(socket, client, discovery, tools, "1", "open_sheet", log, fn ->
            with_bridge(socket, fn send, receive_reply ->
              send.(request(1, "server/discover"))
              assert complete(receive_reply.(), 1)["supportedVersions"] == [Protocol.version()]
              send.(request(2, "tools/list"))
              result = complete(receive_reply.(), 2)

              assert Enum.sort(Enum.map(result["tools"], & &1["name"])) ==
                       Enum.sort(Evaluator.tools())

              assert result["cacheScope"] == "public"

              send.(
                request(3, "tools/call", %{
                  "name" => "click",
                  "arguments" => %{"instance" => "1", "x" => 1, "y" => 2}
                })
              )

              assert %{"isError" => true, "content" => [%{"text" => rejection}]} =
                       complete(receive_reply.(), 3)

              assert rejection =~ "exact named target"

              for id <- 4..10 do
                send.(request(id, "tools/call", %{"name" => "list_instances"}))
                result = complete(receive_reply.(), id)
                assert Protocol.server_info(result) == @server_info
                assert result["structuredContent"] == %{"ok" => true, "instances" => []}
                assert JSON.decode!(hd(result["content"])["text"]) == result["structuredContent"]
              end

              send.(request(11, "tools/call", %{"name" => "list_instances"}))

              assert %{
                       "isError" => true,
                       "content" => [%{"text" => "The eight-call budget has been exhausted."}]
                     } = complete(receive_reply.(), 11)
            end)
          end)

        assert %{calls: 9, failed: 2, named_input: false} = summary
        assert [%{"call" => 1, "rejected_by_evaluator" => true} | _] = read_calls(log)
      end)
    end)
  end

  @tag :relay_integration
  test "cancellation passes through stdio and Unix while a tool is active, with no stale reply on ID reuse" do
    with_controlled_upstream(fn out, client, discovery, tools, control ->
      socket = Path.join(out, "mcp.sock")
      log = Path.join(out, "calls.jsonl")

      {_, summary} =
        Proxy.with_relay(socket, client, discovery, tools, "1", "open_sheet", log, fn ->
          with_bridge(socket, fn send, receive_reply ->
            call = request("reused-id", "tools/call", %{"name" => "list_instances"})
            send.(call)
            assert :gen_tcp.recv(control, 0, @reply_timeout) == {:ok, "started\n"}
            send.(Protocol.cancel("reused-id"))
            assert :gen_tcp.recv(control, 0, @reply_timeout) == {:ok, "cancelled\n"}
            send.(call)

            assert complete(receive_reply.(), "reused-id")["structuredContent"] == %{
                     "ok" => true,
                     "instances" => []
                   }
          end)
        end)

      assert %{calls: 2, failed: 1} = summary

      assert [
               %{"call" => 1, "error" => "Cancelled", "response_bytes" => 0},
               %{"call" => 2, "error" => nil, "response_bytes" => bytes}
             ] = read_calls(log)

      assert bytes == summary.bytes and bytes > 0
    end)
  end

  @tag :relay_integration
  test "cancellation reaches the active tool without draining a backpressured Unix reply" do
    with_controlled_upstream(fn out, client, discovery, tools, control ->
      socket = Path.join(out, "mcp.sock")
      log = Path.join(out, "calls.jsonl")

      {peer, summary} =
        Proxy.with_relay(socket, client, discovery, tools, "1", "file_tree", log, fn ->
          {:ok, peer} =
            :gen_tcp.connect({:local, socket}, 0, [:binary, active: false, recbuf: 4096])

          try do
            send_packet = fn message ->
              :ok = :gen_tcp.send(peer, [JSON.encode_to_iodata!(message), ?\n])
            end

            send_packet.(request("held", "tools/call", %{"name" => "list_instances"}))
            assert :gen_tcp.recv(control, 0, @reply_timeout) == {:ok, "started\n"}

            send_packet.(
              request("large", "tools/call", %{
                "name" => "list_targets",
                "arguments" => %{"instance" => "1"}
              })
            )

            # Synchronize on the write starting without consuming the multi-megabyte frame.
            assert :gen_tcp.recv(peer, 1, @reply_timeout) == {:ok, "{"}
            send_packet.(Protocol.cancel("held"))
            assert :gen_tcp.recv(control, 0, @reply_timeout) == {:ok, "cancelled\n"}
            peer
          rescue
            error ->
              :gen_tcp.close(peer)
              reraise error, __STACKTRACE__
          end
        end)

      # Leave the peer unread and open until with_relay has finished shutting down.
      :ok = :gen_tcp.close(peer)
      assert %{calls: 2, failed: 1, bytes: bytes} = summary
      assert bytes > @pressure_bytes
    end)
  end

  defp with_controlled_upstream(fun) do
    Command.with_temp_dir(fn out ->
      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, packet: :line])

      {:ok, port} = :inet.port(listener)
      args = ["-r", @protocol, "-e", @controlled_upstream, "--", Integer.to_string(port)]

      try do
        Client.with_command(elixir(), args, @root, Path.join(out, "server.log"), fn client,
                                                                                    discovery,
                                                                                    tools ->
          {:ok, control} = :gen_tcp.accept(listener, @reply_timeout)

          try do
            fun.(out, client, discovery, tools, control)
          after
            :gen_tcp.close(control)
          end
        end)
      after
        :gen_tcp.close(listener)
      end
    end)
  end

  defp capture(buffer, rows, elements),
    do: %{
      "editor" => %{"active" => %{"buffer" => buffer, "rows" => rows}},
      "elements" => elements,
      "windows" => []
    }

  defp split_capture(cols, x, left_id) do
    %{
      "editor" => %{
        "panes" => [
          %{"windowId" => 7, "viewport" => %{"cols" => 10}},
          %{"windowId" => left_id, "viewport" => %{"cols" => cols}}
        ]
      },
      "elements" => [
        %{"identifier" => "minga.editor.7.canvas", "frame" => [300, 0, 400, 200]},
        %{"identifier" => "minga.editor.#{left_id}.canvas", "frame" => [x, 0, 300, 200]}
      ]
    }
  end

  defp digest(data), do: Base.encode16(:crypto.hash(:sha256, data), case: :lower)
  defp band_permissions(path), do: Bitwise.band(File.stat!(path).mode, 0o777)
  defp elixir, do: System.find_executable("elixir")
  defp read_calls(path), do: path |> File.stream!() |> Enum.map(&JSON.decode!/1)
  defp request(id, method, params \\ %{}), do: Protocol.request(id, method, params, @client_info)

  defp complete(reply, id) do
    assert %{"jsonrpc" => "2.0", "id" => ^id, "result" => %{"resultType" => "complete"} = result} =
             reply

    assert %{"name" => _, "version" => _} = Protocol.server_info(result)
    result
  end

  defp with_bridge(socket, fun) do
    Command.with_temp_dir(fn working ->
      stdin = Path.join(working, "stdin")
      stderr = Path.join(working, "stderr")
      pipe = Command.input!(stdin)

      port =
        Command.open(elixir(), [@script, "--bridge", socket], @root,
          stdin: stdin,
          stderr: stderr,
          line: 65_536
        )

      send = fn message -> :ok = :file.write(pipe, [JSON.encode_to_iodata!(message), ?\n]) end

      receive_reply = fn ->
        receive do
          {^port, {:data, {:eol, line}}} ->
            JSON.decode!(line)

          {^port, {:exit_status, status}} ->
            flunk("Relay exited with status #{status}: #{File.read!(stderr)}")
        after
          @reply_timeout -> flunk("No reply from benchmark relay: #{File.read!(stderr)}")
        end
      end

      result =
        try do
          fun.(send, receive_reply)
        after
          :ok = :file.close(pipe)
        end

      assert_receive {^port, {:exit_status, 0}}, @reply_timeout
      result
    end)
  end
end
