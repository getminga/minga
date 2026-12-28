defmodule MingaAgent.SessionTranscriptTest do
  use Minga.Test.SessionCase, async: true

  alias Minga.Test.Call

  @moduletag share_session_artifacts: true

  describe "toggle_tool_collapse/2" do
    test "toggles collapsed state of tool call messages" do
      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())
      assert :ok = Session.send_prompt(session, "run tool")
      send_provider_event(session, %Event.AgentStart{})

      send_provider_event(
        session,
        %Event.ToolStart{tool_call_id: "tc1", name: "bash", args: %{}}
      )

      send_provider_event(
        session,
        %Event.ToolEnd{tool_call_id: "tc1", name: "bash", outcome: :complete, result: "output"}
      )

      # GenServer.call after send ensures all handle_info have run
      pairs = Session.messages_with_ids(session)

      {tool_id, {:tool_call, tc}} =
        Enum.find(pairs, fn
          {_id, {:tool_call, _}} -> true
          _ -> false
        end)

      assert tc.collapsed == true

      :ok = Session.toggle_tool_collapse(session, tool_id)

      messages = Session.messages(session)
      {:tool_call, tc} = Enum.find(messages, &match?({:tool_call, _}, &1))
      assert tc.collapsed == false

      flush_messages_changed(session)
      :ok = Session.toggle_tool_collapse(session, 0)
      refute_receive {:agent_event, ^session, :messages_changed}, 20
    end

    @tag :tmp_dir
    test "expanding or collapsing a restored tool result does not renew transcript age",
         %{tmp_dir: dir} do
      id = "old-tool-result"
      saved_at = ~U[2025-01-01 12:00:00Z]

      tool =
        MingaAgent.ToolCall.new("old-call", "read_file")
        |> MingaAgent.ToolCall.complete("saved tool output")

      assert :ok =
               SessionStore.save(
                 %{
                   id: id,
                   timestamp: DateTime.to_iso8601(saved_at),
                   model_name: "test:test-model",
                   messages: [{:user, "Read a file"}, {:tool_call, tool}],
                   usage: MingaAgent.TurnUsage.new(),
                   continuation: MingaAgent.Session.Continuation.new()
                 },
                 dir
               )

      session =
        start_test_session(provider: Minga.Test.SessionMockProvider, session_store_dir: dir)

      assert :ok = Session.load_session(session, id)

      assert [{_, {:user, _}}, {tool_id, {:tool_call, %{collapsed: true}}}] =
               Session.messages_with_ids(session)

      assert :ok = Session.toggle_tool_collapse(session, tool_id)

      assert {^tool_id, {:tool_call, %{collapsed: false}}} =
               List.last(Session.messages_with_ids(session))

      assert Session.metadata(session).last_message_at == saved_at

      assert :ok = Session.toggle_all_tool_collapses(session)

      assert {^tool_id, {:tool_call, %{collapsed: true}}} =
               List.last(Session.messages_with_ids(session))

      assert Session.metadata(session).last_message_at == saved_at
    end

    test "stable ID targets later tool without toggling earlier full-transcript entry" do
      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())
      assert :ok = Session.send_prompt(session, "run tools")
      send_provider_event(session, %Event.AgentStart{})

      send_provider_event(
        session,
        %Event.ToolStart{tool_call_id: "tc1", name: "bash", args: %{}}
      )

      send_provider_event(
        session,
        %Event.ToolEnd{tool_call_id: "tc1", name: "bash", outcome: :complete, result: "first"}
      )

      send_provider_event(
        session,
        %Event.ToolStart{tool_call_id: "tc2", name: "grep", args: %{}}
      )

      send_provider_event(
        session,
        %Event.ToolEnd{tool_call_id: "tc2", name: "grep", outcome: :complete, result: "second"}
      )

      pairs_before = Session.messages_with_ids(session)
      ids_before = Enum.map(pairs_before, &elem(&1, 0))

      tools_before =
        Enum.filter(pairs_before, fn {_id, message} -> match?({:tool_call, _}, message) end)

      [{_first_id, {:tool_call, first_before}}, {later_id, {:tool_call, later_before}}] =
        tools_before

      assert first_before.collapsed == true
      assert later_before.collapsed == true

      :ok = Session.toggle_tool_collapse(session, later_id)

      pairs_after = Session.messages_with_ids(session)

      tools_after =
        Enum.filter(pairs_after, fn {_id, message} -> match?({:tool_call, _}, message) end)

      [{_first_id, {:tool_call, first_after}}, {^later_id, {:tool_call, later_after}}] =
        tools_after

      assert first_after.collapsed == true
      assert later_after.collapsed == false
      assert Enum.map(pairs_after, &elem(&1, 0)) == ids_before
    end
  end

  describe "tool execution timing" do
    test "tool auto-expands on first ToolUpdate" do
      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())
      assert :ok = Session.send_prompt(session, "run bash")
      send_provider_event(session, %Event.AgentStart{})

      send_provider_event(
        session,
        %Event.ToolStart{tool_call_id: "tc1", name: "bash", args: %{}}
      )

      # Tool starts collapsed
      messages = Session.messages(session)
      {:tool_call, tc} = Enum.find(messages, &match?({:tool_call, _}, &1))
      assert tc.collapsed == true

      # ToolUpdate auto-expands
      send_provider_event(
        session,
        %Event.ToolUpdate{tool_call_id: "tc1", name: "bash", partial_result: "line 1\n"}
      )

      messages = Session.messages(session)
      {:tool_call, tc} = Enum.find(messages, &match?({:tool_call, _}, &1))
      assert tc.collapsed == false
      assert tc.result == "line 1\n"
    end

    test "tool re-collapses on ToolEnd with duration" do
      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())
      assert :ok = Session.send_prompt(session, "run bash")
      send_provider_event(session, %Event.AgentStart{})

      send_provider_event(
        session,
        %Event.ToolStart{tool_call_id: "tc1", name: "bash", args: %{}}
      )

      send_provider_event(
        session,
        %Event.ToolEnd{tool_call_id: "tc1", name: "bash", outcome: :complete, result: "done"}
      )

      messages = Session.messages(session)
      {:tool_call, tc} = Enum.find(messages, &match?({:tool_call, _}, &1))
      assert tc.collapsed == true
      assert tc.status == :complete
      assert is_integer(tc.duration_ms)
      assert tc.duration_ms >= 0
    end
  end

  describe "ToolFileChanged event" do
    test "broadcasts file_changed with before/after content" do
      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())
      assert :ok = Session.send_prompt(session, "edit file")

      event = %Event.ToolFileChanged{
        tool_call_id: "tc1",
        path: "lib/foo.ex",
        before_content: "old content",
        after_content: "new content"
      }

      send_provider_event(session, event)

      assert_receive {:agent_event, _,
                      {:file_changed, _session_id, "lib/foo.ex", "old content", "new content",
                       "tc1", _tool_name}}
    end

    test "captures file diff preview on the matching tool call" do
      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())
      assert :ok = Session.send_prompt(session, "write file")
      send_provider_event(session, %Event.AgentStart{})

      send_provider_event(
        session,
        %Event.ToolStart{
          tool_call_id: "tc1",
          name: "write_file",
          args: %{"path" => "lib/foo.ex", "content" => "new content"}
        }
      )

      send_provider_event(
        session,
        %Event.ToolEnd{
          tool_call_id: "tc1",
          name: "write_file",
          outcome: :complete,
          result: "wrote file"
        }
      )

      send_provider_event(
        session,
        %Event.ToolFileChanged{
          tool_call_id: "tc1",
          path: "lib/foo.ex",
          before_content: "old content",
          after_content: "new content"
        }
      )

      Call.state(session)

      assert_receive {:agent_event, _,
                      {:file_changed, _session_id, "lib/foo.ex", "old content", "new content",
                       "tc1", _tool_name}}

      tool_call =
        Session.messages(session)
        |> Enum.find_value(fn
          {:tool_call, tool_call} -> tool_call
          _ -> nil
        end)

      assert tool_call.preview.kind == :diff
      assert tool_call.preview.summary == "lib/foo.ex"
      assert "file: lib/foo.ex" in tool_call.preview.lines
      assert "-old content" in tool_call.preview.lines
      assert "+new content" in tool_call.preview.lines
    end

    test "appends the file-change notice synchronously before the subsequent assistant reply" do
      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())
      assert :ok = Session.send_prompt(session, "edit file")
      send_provider_event(session, %Event.AgentStart{})

      send_provider_event(
        session,
        %Event.ToolStart{
          tool_call_id: "tc1",
          name: "edit",
          args: %{"path" => "lib/retry.ex"}
        }
      )

      send_provider_event(
        session,
        %Event.ToolFileChanged{
          tool_call_id: "tc1",
          path: "lib/retry.ex",
          before_content: "old",
          after_content: "new"
        }
      )

      send_provider_event(session, %Event.TextDelta{delta: "Updated retry logic."})
      Call.state(session)

      messages = Session.messages(session)

      notice_index =
        Enum.find_index(messages, fn
          {:system, "Edited retry.ex", :info} -> true
          _other -> false
        end)

      reply_index =
        Enum.find_index(messages, fn
          {:assistant, text} -> String.contains?(text, "Updated retry logic.")
          _other -> false
        end)

      assert is_integer(notice_index)
      assert is_integer(reply_index)
      assert notice_index < reply_index
    end

    test "orders Native edit_file notice before the immediately streamed assistant reply" do
      {:ok, dir} = Minga.Project.Root.canonical_path(Minga.Test.TempDir.create!())
      lib_dir = Path.join(dir, "lib")
      File.mkdir_p!(lib_dir)
      path = Path.join(lib_dir, "retry.ex")
      original = "def retry?(_reason), do: true\n"
      File.write!(path, original)

      oauth_path = Path.join(dir, "credentials/oauth.json")

      assert :ok =
               MingaAgent.OAuth.write_oauth_file(
                 %{
                   access: "fixture-access",
                   refresh: "fixture-refresh",
                   account_id: "fixture-account",
                   expires: System.system_time(:millisecond) + 3_600_000
                 },
                 oauth_path
               )

      credential_opts = [
        config_dir: Path.join(dir, "credentials"),
        env: %{},
        oauth_path: oauth_path
      ]

      resolver_opts =
        MingaAgent.Test.ModelSelectionFixture.resolver_opts(model_id: "gpt-6.1-sol")
        |> Keyword.delete(:credential_snapshot)

      events = :"native_order_events_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :duplicate, name: events})
      options = start_supervised!({Minga.Config.Options, name: nil, events_registry: events})
      assert {:ok, :none} = Minga.Config.Options.set(options, :agent_tool_approval, :none)

      event_log =
        start_supervised!(
          {MingaAgent.EventLog,
           name: nil,
           db_dir: Path.join(dir, "events"),
           retention_sweep?: false,
           health_check: :none}
        )

      artifact_suffix = System.unique_integer([:positive])

      artifact_opts = [
        name: nil,
        root: Path.join(dir, "artifacts"),
        quota: Module.concat(__MODULE__, "NativeOrderQuota#{artifact_suffix}"),
        registry: Module.concat(__MODULE__, "NativeOrderRegistry#{artifact_suffix}"),
        store_supervisor: Module.concat(__MODULE__, "NativeOrderStores#{artifact_suffix}")
      ]

      start_supervised!({MingaAgent.ArtifactSupervisor, artifact_opts})
      {:ok, artifact_runtime} = MingaAgent.ArtifactSupervisor.runtime(artifact_opts)

      call_count = :counters.new(1, [:atomics])

      client = fn _model, messages, opts ->
        with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, opts) do
          count = :counters.get(call_count, 1)
          :counters.add(call_count, 1, 1)

          chunks =
            if count == 0 do
              [
                ReqLLM.StreamChunk.tool_call(
                  "edit_file",
                  %{
                    "path" => path,
                    "expected_revision" =>
                      Minga.Buffer.FileMutation.revision(original, nil, {:project_view, path}),
                    "edits" => [
                      %{
                        "old_text" => "def retry?(_reason), do: true",
                        "new_text" => "def retry?(reason), do: reason != :usage_limit_reached"
                      }
                    ]
                  },
                  %{id: "tc_edit_retry", index: 0}
                ),
                ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
              ]
            else
              [
                ReqLLM.StreamChunk.text("Updated retry logic."),
                ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
              ]
            end

          MingaAgent.Test.NativeProviderFixture.build_stream_response(chunks)
        end
      end

      session =
        start_test_session(
          provider: MingaAgent.Providers.Native,
          options_server: options,
          event_log_server: event_log,
          artifact_runtime: artifact_runtime,
          credentials_snapshot_fn: fn -> MingaAgent.Credentials.snapshot(credential_opts) end,
          provider_opts: [
            model: "openai:gpt-6.1-sol",
            model_resolver_opts: resolver_opts,
            credential_opts: credential_opts,
            project_root: dir,
            llm_client: client,
            tools: MingaAgent.Tools.all(project_root: dir),
            config: MingaAgent.Test.NativeProviderFixture.agent_config(tool_approval: :none)
          ]
        )

      assert :ok = Session.subscribe(session)
      assert :ok = Session.send_prompt(session, "Stop retrying on usage limits.")

      receive do
        {:agent_event, ^session, {:status_changed, :idle}} ->
          :ok

        {:agent_event, ^session, {:error, message}} ->
          flunk("native turn failed: #{inspect(message)}")
      after
        10_000 ->
          flunk("timed out waiting for native turn to finish")
      end

      messages = Session.messages(session)

      notice_index =
        Enum.find_index(messages, fn
          {:system, "Modified lib/retry.ex", :info} -> true
          _other -> false
        end)

      reply_index =
        Enum.find_index(messages, fn
          {:assistant, text} -> String.contains?(text, "Updated retry logic.")
          _other -> false
        end)

      assert is_integer(notice_index), "expected Modified lib/retry.ex in #{inspect(messages)}"
      assert is_integer(reply_index), "expected assistant reply in #{inspect(messages)}"
      assert notice_index < reply_index
    end
  end

  describe "thinking block collapse" do
    test "live thinking stays open while it streams and folds when the answer starts" do
      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())
      assert :ok = Session.send_prompt(session, "think")
      send_provider_event(session, %Event.AgentStart{})
      send_provider_event(session, %Event.ThinkingDelta{delta: "Let me think..."})

      # While thinking, the block should be expanded
      messages = Session.messages(session)

      thinking =
        Enum.find(messages, fn
          {:thinking, _, _, _} -> true
          _ -> false
        end)

      assert {:thinking, _, false, nil} = thinking

      # TextDelta arrives: the thinking folds to its one row so the answer reads from its first word
      send_provider_event(session, %Event.TextDelta{delta: "Here is my answer"})

      messages = Session.messages(session)

      thinking =
        Enum.find(messages, fn
          {:thinking, _, _, _} -> true
          _ -> false
        end)

      assert {:thinking, _, true, duration_ms} = thinking
      assert is_integer(duration_ms) and duration_ms >= 1

      # AgentEnd: thinking collapses now that the turn is complete
      send_provider_event(session, %Event.AgentEnd{usage: nil})

      messages = Session.messages(session)

      thinking =
        Enum.find(messages, fn
          {:thinking, _, _, _} -> true
          _ -> false
        end)

      assert {:thinking, _, true, ^duration_ms} = thinking
    end

    test "stopping a turn while thinking is live folds it and records duration" do
      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())
      assert :ok = Session.send_prompt(session, "think")
      send_provider_event(session, %Event.AgentStart{})
      send_provider_event(session, %Event.ThinkingDelta{delta: "Working out the answer..."})

      assert :ok = Session.abort(session)

      thinking =
        Enum.find(Session.messages(session), fn
          {:thinking, _, _, _} -> true
          _ -> false
        end)

      assert {:thinking, "Working out the answer...", true, duration_ms} = thinking
      assert is_integer(duration_ms) and duration_ms >= 1
    end

    test "toggle_all_tool_collapses also toggles thinking blocks" do
      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())
      assert :ok = Session.send_prompt(session, "think and run")
      send_provider_event(session, %Event.AgentStart{})
      send_provider_event(session, %Event.ThinkingDelta{delta: "hmm"})
      send_provider_event(session, %Event.TextDelta{delta: "answer"})

      send_provider_event(
        session,
        %Event.ToolStart{tool_call_id: "tc1", name: "bash", args: %{}}
      )

      send_provider_event(
        session,
        %Event.ToolEnd{tool_call_id: "tc1", name: "bash", outcome: :complete, result: "ok"}
      )

      # End the turn so thinking blocks collapse
      send_provider_event(session, %Event.AgentEnd{usage: nil})

      # Both should be collapsed
      messages = Session.messages(session)

      assert Enum.any?(
               messages,
               &match?({:thinking, _, true, duration_ms} when is_integer(duration_ms), &1)
             )

      assert Enum.any?(messages, &match?({:tool_call, %{collapsed: true}}, &1))

      # Toggle all should expand both while preserving recorded thinking duration
      :ok = Session.toggle_all_tool_collapses(session)

      messages = Session.messages(session)

      assert Enum.any?(
               messages,
               &match?({:thinking, _, false, duration_ms} when is_integer(duration_ms), &1)
             )

      assert Enum.any?(messages, &match?({:tool_call, %{collapsed: false}}, &1))
    end
  end

  describe "message IDs" do
    @tag :tmp_dir
    test "IDs increment across turns and reset for new or loaded sessions", %{tmp_dir: dir} do
      session =
        start_test_session(
          provider: Minga.Test.SessionMockProvider,
          provider_opts: [],
          session_store_dir: dir
        )

      Session.subscribe(session)
      assert [{1, {:system, _, :info}}] = Session.messages_with_ids(session)

      :ok = Session.send_prompt(session, "first")
      await_turn_complete()
      pairs_after_first = Session.messages_with_ids(session)
      assert Enum.map(pairs_after_first, &elem(&1, 0)) == [1, 2, 3, 4]

      :ok = Session.send_prompt(session, "second")
      await_turn_complete()
      pairs_after_second = Session.messages_with_ids(session)
      ids_after_second = Enum.map(pairs_after_second, &elem(&1, 0))
      assert ids_after_second == Enum.sort(ids_after_second)
      assert ids_after_second == Enum.uniq(ids_after_second)
      assert length(pairs_after_second) == length(Session.messages(session))

      :ok = Session.new_session(session)
      assert_receive {:agent_event, _, {:status_changed, :idle}}
      assert [{1, {:system, _, :info}}] = Session.messages_with_ids(session)

      loaded_id = "id-test-session-#{System.unique_integer([:positive])}"

      SessionStore.save(
        %{
          id: loaded_id,
          timestamp: DateTime.to_iso8601(DateTime.utc_now()),
          model_name: "test-model",
          messages: [{:user, "loaded"}, {:assistant, "reply"}],
          continuation: MingaAgent.Session.Continuation.new(),
          usage: %MingaAgent.TurnUsage{
            input: 10,
            output: 5,
            cache_read: 0,
            cache_write: 0,
            cost: 0.001
          }
        },
        dir
      )

      :ok = Session.load_session(session, loaded_id)
      assert_receive {:agent_event, _, {:status_changed, :idle}}

      assert [{1, {:user, "loaded"}}, {2, {:assistant, "reply"}}] =
               Session.messages_with_ids(session)
    end

    test "streaming text deltas keep one assistant ID" do
      slow_session = start_slow_turn("hello")

      pairs_during = Session.messages_with_ids(slow_session)
      assert Enum.map(pairs_during, &elem(&1, 0)) == [1, 2, 3]

      send_provider_event(slow_session, %Event.TextDelta{delta: " world"})

      pairs_after_delta = Session.messages_with_ids(slow_session)
      assert Enum.map(pairs_after_delta, &elem(&1, 0)) == [1, 2, 3]
      assert {3, {:assistant, text}} = Enum.at(pairs_after_delta, -1)
      assert String.contains?(text, "world")

      finish_slow_turn(slow_session)

      pairs_final = Session.messages_with_ids(slow_session)
      assert Enum.map(pairs_final, &elem(&1, 0)) == [1, 2, 3, 4]
      assert length(pairs_final) == length(Session.messages(slow_session))
    end

    test "thinking deltas get one stable ID, then assistant gets the next" do
      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())
      assert :ok = Session.send_prompt(session, "think")
      send_provider_event(session, %Event.AgentStart{})
      send_provider_event(session, %Event.ThinkingDelta{delta: "hmm"})
      send_provider_event(session, %Event.ThinkingDelta{delta: " ok"})

      pairs_thinking = Session.messages_with_ids(session)
      assert Enum.map(pairs_thinking, &elem(&1, 0)) == [1, 2, 3]
      assert {3, {:thinking, "hmm ok", _collapsed, nil}} = Enum.at(pairs_thinking, -1)

      send_provider_event(session, %Event.TextDelta{delta: "answer"})
      pairs_with_assistant = Session.messages_with_ids(session)

      assert Enum.map(pairs_with_assistant, &elem(&1, 0)) == [1, 2, 3, 4]
      assert {4, {:assistant, "answer"}} = Enum.at(pairs_with_assistant, -1)
      assert length(pairs_with_assistant) == length(Session.messages(session))
    end

    test "tool updates keep a stable tool message ID" do
      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())
      assert :ok = Session.send_prompt(session, "run tool")
      send_provider_event(session, %Event.AgentStart{})

      send_provider_event(
        session,
        %Event.ToolStart{tool_call_id: "tc1", name: "bash", args: %{}}
      )

      pairs_start = Session.messages_with_ids(session)
      {tool_id, {:tool_call, tc_start}} = Enum.at(pairs_start, -1)
      assert tc_start.status == :running

      send_provider_event(
        session,
        %Event.ToolUpdate{tool_call_id: "tc1", name: "bash", partial_result: "output"}
      )

      pairs_update = Session.messages_with_ids(session)
      assert {^tool_id, {:tool_call, %{result: "output"}}} = Enum.at(pairs_update, -1)

      send_provider_event(
        session,
        %Event.ToolEnd{tool_call_id: "tc1", name: "bash", outcome: :complete, result: "done"}
      )

      pairs_end = Session.messages_with_ids(session)
      assert {^tool_id, {:tool_call, %{status: :complete}}} = Enum.at(pairs_end, -1)
      assert length(pairs_end) == length(Session.messages(session))
    end

    test "message mutations preserve existing IDs" do
      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())
      assert :ok = Session.send_prompt(session, "mutate")
      send_provider_event(session, %Event.AgentStart{})
      send_provider_event(session, %Event.ThinkingDelta{delta: "thinking..."})

      send_provider_event(
        session,
        %Event.ToolStart{tool_call_id: "tc1", name: "bash", args: %{}}
      )

      send_provider_event(
        session,
        %Event.ToolEnd{tool_call_id: "tc1", name: "bash", outcome: :complete, result: "ok"}
      )

      pairs_before = Session.messages_with_ids(session)
      ids_before = Enum.map(pairs_before, &elem(&1, 0))

      {tool_id, _message} =
        Enum.find(pairs_before, fn {_id, msg} -> match?({:tool_call, _}, msg) end)

      :ok = Session.toggle_tool_collapse(session, tool_id)
      assert Enum.map(Session.messages_with_ids(session), &elem(&1, 0)) == ids_before

      :ok = Session.toggle_all_tool_collapses(session)
      assert Enum.map(Session.messages_with_ids(session), &elem(&1, 0)) == ids_before

      :ok = Session.abort(session)
      ids_after_abort = Session.messages_with_ids(session) |> Enum.map(&elem(&1, 0))
      assert Enum.take(ids_after_abort, length(ids_before)) == ids_before
      assert length(ids_after_abort) == length(ids_before) + 1
      assert length(Session.messages_with_ids(session)) == length(Session.messages(session))
    end

    test "system messages assign later IDs" do
      session = start_subscribed_session()
      pairs_before = Session.messages_with_ids(session)
      max_id_before = pairs_before |> Enum.map(&elem(&1, 0)) |> Enum.max()

      Session.add_system_message(session, "hello from test")
      pairs_after = Session.messages_with_ids(session)
      ids_after = Enum.map(pairs_after, &elem(&1, 0))

      assert length(ids_after) == length(pairs_before) + 1
      assert Enum.at(ids_after, -1) > max_id_before
      assert length(pairs_after) == length(Session.messages(session))
    end
  end

  defp flush_messages_changed(session) do
    receive do
      {:agent_event, ^session, :messages_changed} -> flush_messages_changed(session)
    after
      0 -> :ok
    end
  end
end
