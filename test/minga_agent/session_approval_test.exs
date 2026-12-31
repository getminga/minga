defmodule MingaAgent.SessionApprovalTest do
  use Minga.Test.SessionCase, async: true

  alias MingaAgent.Test.ModelSelectionFixture
  alias MingaAgent.ToolApproval.Public
  alias MingaAgent.ToolApproval.Target

  @moduletag share_session_artifacts: true

  describe "tool approval" do
    test "ToolApproval event stores pending approval and broadcasts" do
      session =
        start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())

      assert :ok = Session.send_prompt(session, "request an approval")
      assert_receive {:continuation_request, request}

      approval = %Event.ToolApproval{
        tool_call_id: "tc1",
        name: "shell",
        args: %{"command" => "rm -rf /"},
        reply_to: self()
      }

      send_provider_event(session, approval)

      # Broadcast should arrive
      assert_receive {:agent_event, ^session,
                      {:approval_pending, %Public{target: %Target{} = target} = data}}

      assert data.name == "shell"
      assert target.tool_call_id == "tc1"
      assert target.request_id == request.request_id
      assert is_binary(target.session_id) and target.session_id != ""
      assert data.args == %{"command" => "rm -rf /"}
      assert data.preview.kind == :command
      assert data.preview.summary == "rm -rf /"
      assert Session.editor_snapshot(session).pending_approval == data
      assert Session.editor_snapshot(session).display_status == :approval_waiting
      assert_receive {:agent_event, ^session, {:display_status_changed, :approval_waiting}}
      refute_received {:agent_event, ^session, {:display_status_changed, :approval_waiting}}
      refute Map.has_key?(data, :tool_call_id)
      refute Map.has_key?(data, :reply_to)
    end

    test "stale approval requests cannot reactivate an idle session" do
      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())
      send_approval(session)
      target = approval_target(session)
      assert :ok = Session.abort(session)
      assert_receive {:tool_approval_response, "tc1", :reject}

      send_provider_event(session, %Event.ToolApproval{
        tool_call_id: "tc-stale",
        name: "shell",
        args: %{"command" => "pwd"},
        reply_to: self()
      })

      assert_receive {:tool_approval_response, "tc-stale", :reject}
      assert :ok = Session.set_tool_trust(session, "shell", :session)

      send_provider_event(session, %Event.ToolApproval{
        tool_call_id: "tc-trusted-stale",
        name: "shell",
        args: %{"command" => "pwd"},
        reply_to: self()
      })

      assert_receive {:tool_approval_response, "tc-trusted-stale", :reject}
      refute_received {:agent_event, _, {:tool_auto_approved, "tc-trusted-stale", _, _}}
      assert Session.status(session) == :idle
      assert {:error, :stale_request} = Session.respond_to_approval(session, target, :approve)
      assert Session.editor_snapshot(session).pending_approval == nil
    end

    test "respond_to_approval resolves each supported decision" do
      for {decision, execution_decision} <- [
            {:approve, :approve},
            {:approve_session, :approve},
            {:approve_turn, :approve},
            {:reject, :reject}
          ] do
        session =
          start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())

        send_approval(session)
        target = approval_target(session)

        assert :ok = Session.respond_to_approval(session, target, decision)
        assert_receive {:tool_approval_response, "tc1", ^execution_decision}

        assert_receive {:agent_event, ^session, {:approval_resolved, ^target, ^decision}}

        assert {:error, :no_pending_approval} =
                 Session.respond_to_approval(session, target, :approve)

        refute_received {:tool_approval_response, "tc1", _}
        refute_received {:agent_event, ^session, {:approval_resolved, _, _}}

        if decision == :reject do
          messages = Session.messages(session)
          assert Enum.any?(messages, &match?({:system, "Denied shell" <> _, :info}, &1))
        end
      end
    end

    test "explicit denial updates the current call before retiring controls and ignores late partials" do
      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())
      assert :ok = Session.send_prompt(session, "run shell")
      send_provider_event(session, %Event.AgentStart{})

      send_provider_event(session, %Event.ToolStart{tool_call_id: "tc1", name: "shell", args: %{}})

      send_provider_event(session, %Event.ToolApproval{
        tool_call_id: "tc1",
        name: "shell",
        args: %{},
        reply_to: self()
      })

      target = approval_target(session)
      assert :ok = Session.respond_to_approval(session, target, :reject)
      assert Session.editor_snapshot(session).pending_approval == nil
      assert Session.editor_snapshot(session).display_status == Session.status(session)

      assert {:tool_call, %{status: :denied, result: "Tool rejected by user", duration_ms: nil}} =
               Enum.find(Session.messages(session), &match?({:tool_call, _}, &1))

      send_provider_event(session, %Event.ToolUpdate{
        tool_call_id: "tc1",
        name: "shell",
        partial_result: "late"
      })

      assert {:tool_call, %{status: :denied, result: "Tool rejected by user"}} =
               Enum.find(Session.messages(session), &match?({:tool_call, _}, &1))

      refute_received {:agent_event, ^session, {:tool_update, "tc1", _, _}}

      send_provider_event(session, %Event.ToolEnd{
        tool_call_id: "tc1",
        name: "shell",
        outcome: :error,
        is_error: true,
        result: "conflict"
      })

      refute_received {:agent_event, ^session, {:tool_ended, %Event.ToolEnd{}}}

      send_provider_event(session, %Event.ToolEnd{
        tool_call_id: "tc1",
        name: "shell",
        outcome: :denied,
        is_error: true,
        result: "Tool rejected by user"
      })

      assert_receive {:agent_event, ^session, {:tool_ended, %Event.ToolEnd{outcome: :denied}}}
    end

    test "remote resolution requires driver authority and the complete pending target" do
      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())
      driver = self()
      assert :ok = Session.subscribe(session, driver, role: :driver)
      send_approval(session)
      target = approval_target(session)
      other_tool = Target.new(target.session_id, target.request_id, "other-tc")

      assert :ok = Session.unsubscribe(session, driver)
      assert :ok = Session.subscribe(session, driver, role: :viewer)

      assert {:error, :not_driver} =
               Session.respond_to_approval_as(session, driver, target, :approve_session)

      assert {:error, :not_driver} =
               Session.respond_to_approval_as(session, driver, other_tool, :approve_session)

      assert approval_target(session) == target
      assert Session.list_tool_trust(session) == %{}
      refute_received {:tool_approval_response, "tc1", _}
      refute_received {:agent_event, ^session, {:approval_resolved, _, _}}
      assert :ok = Session.claim_driver(session, driver)

      assert {:error, :approval_not_found} =
               Session.respond_to_approval_as(session, driver, other_tool, :approve_session)

      assert approval_target(session) == target
      assert Session.list_tool_trust(session) == %{}
      refute_received {:tool_approval_response, "tc1", _}
      assert :ok = Session.respond_to_approval_as(session, driver, target, :approve)
      assert_receive {:tool_approval_response, "tc1", :approve}

      assert_receive {:agent_event, ^session, {:approval_resolved, ^target, :approve}}

      assert {:error, :no_pending_approval} =
               Session.respond_to_approval_as(session, driver, target, :approve_session)

      assert Session.list_tool_trust(session) == %{}
      refute_received {:tool_approval_response, "tc1", _}
      refute_received {:agent_event, ^session, {:approval_resolved, _, _}}
    end

    test "a new request reusing a tool id rejects stale targets without resolving or granting trust" do
      session =
        start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())

      send_approval(session)
      assert_receive {:continuation_request, first_request}
      old_target = approval_target(session)
      assert old_target.request_id == first_request.request_id
      assert :ok = Session.respond_to_approval(session, old_target, :approve)
      assert_receive {:tool_approval_response, "tc1", :approve}

      assert_receive {:agent_event, ^session, {:approval_resolved, ^old_target, :approve}}

      assert :ok = Session.abort(session)
      send_approval(session)
      assert_receive {:continuation_request, second_request}
      target = approval_target(session)
      pending = Session.editor_snapshot(session).pending_approval
      assert target.session_id == old_target.session_id
      assert target.tool_call_id == old_target.tool_call_id
      assert target.request_id == second_request.request_id
      refute target.request_id == old_target.request_id

      invalid_targets = [
        {old_target, :stale_request},
        {Target.new("other-session", target.request_id, target.tool_call_id), :stale_session},
        {Target.new(target.session_id, target.request_id, "other-tool"), :approval_not_found}
      ]

      for {invalid_target, error} <- invalid_targets,
          decision <- [:approve, :approve_session, :approve_turn, :reject] do
        assert {:error, ^error} = Session.respond_to_approval(session, invalid_target, decision)
        assert Session.editor_snapshot(session).pending_approval == pending
        assert Session.list_tool_trust(session) == %{}
        refute_received {:tool_approval_response, "tc1", _}
        refute_received {:agent_event, ^session, {:approval_resolved, _, _}}
      end

      assert :ok = Session.respond_to_approval(session, target, :reject)
      assert_receive {:tool_approval_response, "tc1", :reject}

      assert_receive {:agent_event, ^session, {:approval_resolved, ^target, :reject}}

      assert {:error, :no_pending_approval} =
               Session.respond_to_approval(session, target, :approve_session)

      assert Session.list_tool_trust(session) == %{}
      refute_received {:tool_approval_response, "tc1", _}
      refute_received {:agent_event, ^session, {:approval_resolved, _, _}}
    end

    test "approve_session and approve_turn set the matching tool trust scope" do
      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())
      send_approval(session)

      assert :ok =
               Session.respond_to_approval(session, approval_target(session), :approve_session)

      assert_receive {:tool_approval_response, "tc1", :approve}
      assert Session.list_tool_trust(session) == %{"shell:rm -rf /" => :session}

      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())
      send_approval(session)
      assert :ok = Session.respond_to_approval(session, approval_target(session), :approve_turn)
      assert_receive {:tool_approval_response, "tc1", :approve}
      assert Session.list_tool_trust(session) == %{"shell:rm -rf /" => :turn}
    end

    test "approval session trust for shell is scoped to the approved command" do
      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())
      send_approval(session)

      assert :ok =
               Session.respond_to_approval(session, approval_target(session), :approve_session)

      assert_receive {:tool_approval_response, "tc1", :approve}

      send_provider_event(session, %Event.ToolApproval{
        tool_call_id: "tc_same",
        name: "shell",
        args: %{"command" => "rm -rf /"},
        reply_to: self()
      })

      assert_receive {:tool_approval_response, "tc_same", :approve}

      assert_receive {:agent_event, _, {:tool_auto_approved, "tc_same", "shell", :session}}

      send_provider_event(session, %Event.ToolApproval{
        tool_call_id: "tc_other",
        name: "shell",
        args: %{"command" => "pwd"},
        reply_to: self()
      })

      assert_receive {:agent_event, _, {:approval_pending, pending}}
      assert %Public{target: %Target{tool_call_id: "tc_other"}} = pending
      refute_received {:tool_approval_response, "tc_other", :approve}
    end

    test "approval session trust for MCP tools is scoped to the approved arguments" do
      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())
      assert :ok = Session.send_prompt(session, "delete tmp/a.txt")

      send_provider_event(session, %Event.ToolApproval{
        tool_call_id: "tc_mcp",
        name: "mcp_files__delete",
        args: %{"path" => "tmp/a.txt"},
        reply_to: self()
      })

      assert_receive {:agent_event, _, {:approval_pending, _}}

      assert :ok =
               Session.respond_to_approval(session, approval_target(session), :approve_session)

      assert_receive {:tool_approval_response, "tc_mcp", :approve}

      trust = Session.list_tool_trust(session)
      assert [key] = Map.keys(trust)
      assert key =~ ~r/^mcp_files__delete:[0-9a-f]{64}$/
      assert trust[key] == :session

      send_provider_event(session, %Event.ToolApproval{
        tool_call_id: "tc_mcp_same",
        name: "mcp_files__delete",
        args: %{"path" => "tmp/a.txt"},
        reply_to: self()
      })

      assert_receive {:tool_approval_response, "tc_mcp_same", :approve}

      assert_receive {:agent_event, _,
                      {:tool_auto_approved, "tc_mcp_same", "mcp_files__delete", :session}}

      refute_received {:agent_event, _, {:approval_pending, _}}

      send_provider_event(session, %Event.ToolApproval{
        tool_call_id: "tc_mcp_other",
        name: "mcp_files__delete",
        args: %{"path" => "tmp/b.txt"},
        reply_to: self()
      })

      assert_receive {:agent_event, _, {:approval_pending, pending}}
      assert %Public{target: %Target{tool_call_id: "tc_mcp_other"}} = pending
      refute_received {:tool_approval_response, "tc_mcp_other", :approve}
    end

    test "bare approve sets no tool trust" do
      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())
      send_approval(session)
      assert :ok = Session.respond_to_approval(session, approval_target(session), :approve)
      assert_receive {:tool_approval_response, "tc1", :approve}
      assert Session.list_tool_trust(session) == %{}
    end

    test "trusted tool approvals are auto-approved without pending approval" do
      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())
      send_approval(session)
      target = approval_target(session)
      assert :ok = Session.respond_to_approval(session, target, :approve)
      assert_receive {:tool_approval_response, "tc1", :approve}
      assert :ok = Session.set_tool_trust(session, "shell", :session)

      approval = %Event.ToolApproval{
        tool_call_id: "tc_auto",
        name: "shell",
        args: %{"command" => "pwd"},
        reply_to: self()
      }

      send_provider_event(session, approval)

      assert_receive {:tool_approval_response, "tc_auto", :approve}

      assert_receive {:agent_event, _, {:tool_auto_approved, "tc_auto", "shell", :session}}

      refute_received {:agent_event, _, {:tool_auto_approved, "tc_auto", "shell", :session}}

      refute_received {:agent_event, _, {:approval_pending, _}}

      assert {:error, :no_pending_approval} =
               Session.respond_to_approval(session, target, :approve)
    end

    test "trusted approval remains safe while another approval is pending" do
      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())
      assert :ok = Session.send_prompt(session, "run tools")
      assert :ok = Session.set_tool_trust(session, "shell", :session)

      send_provider_event(session, %Event.ToolApproval{
        tool_call_id: "tc_pending",
        name: "read_file",
        args: %{"path" => "README.md"},
        reply_to: self()
      })

      assert_receive {:agent_event, ^session,
                      {:approval_pending, %Public{target: %Target{tool_call_id: "tc_pending"}}}}

      target = approval_target(session)

      send_provider_event(session, %Event.ToolApproval{
        tool_call_id: "tc_auto",
        name: "shell",
        args: %{"command" => "pwd"},
        reply_to: self()
      })

      assert_receive {:tool_approval_response, "tc_auto", :approve}

      assert_receive {:agent_event, _, {:tool_auto_approved, "tc_auto", "shell", :session}}

      assert :ok = Session.respond_to_approval(session, target, :reject)
      assert_receive {:tool_approval_response, "tc_pending", :reject}
    end

    test "auto-approved scope survives active updates and completion" do
      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())
      assert :ok = Session.send_prompt(session, "run shell")
      send_provider_event(session, %Event.AgentStart{})
      assert :ok = Session.set_tool_trust(session, "shell", :turn)

      approval = %Event.ToolApproval{
        tool_call_id: "tc_auto",
        name: "shell",
        args: %{"command" => "pwd"},
        reply_to: self()
      }

      send_provider_event(session, approval)
      assert_receive {:tool_approval_response, "tc_auto", :approve}

      send_provider_event(session, %Event.ToolStart{
        tool_call_id: "tc_auto",
        name: "shell",
        args: %{"command" => "pwd"}
      })

      assert {:tool_call, %{auto_approved_scope: :turn}} =
               Enum.find(Session.messages(session), &match?({:tool_call, _}, &1))

      send_provider_event(session, %Event.ToolUpdate{
        tool_call_id: "tc_auto",
        name: "shell",
        partial_result: "out"
      })

      assert {:tool_call, %{auto_approved_scope: :turn, result: "out"}} =
               Enum.find(Session.messages(session), &match?({:tool_call, _}, &1))

      send_provider_event(session, %Event.ToolEnd{
        tool_call_id: "tc_auto",
        name: "shell",
        outcome: :complete,
        result: "done",
        is_error: false
      })

      assert {:tool_call, %{auto_approved_scope: :turn, result: "done"}} =
               Enum.find(Session.messages(session), &match?({:tool_call, _}, &1))
    end

    test "turn trust clears when the session returns to idle while session trust persists" do
      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())
      assert :ok = Session.send_prompt(session, "run trust")
      assert :ok = Session.set_tool_trust(session, "shell", :turn)
      assert :ok = Session.set_tool_trust(session, "read_file", :session)

      send_provider_event(session, %Event.AgentStart{})
      send_provider_event(session, %Event.AgentEnd{})

      assert Session.list_tool_trust(session) == %{"read_file" => :session}
    end

    test "turn trust clears before automatically queued follow-up turns" do
      dir = Minga.Test.TempDir.create!()
      test_pid = self()
      File.write!(Path.join(dir, "test.txt"), "file contents")
      call_count = :counters.new(1, [:atomics])
      credential_opts = ModelSelectionFixture.oauth_fixture_opts(dir)

      resolver_opts =
        ModelSelectionFixture.resolver_opts(model_id: "gpt-6.1-sol")
        |> Keyword.delete(:credential_snapshot)

      events = :"queued_turn_approval_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :duplicate, name: events})

      options =
        start_supervised!({Minga.Config.Options, name: nil, events_registry: events})

      assert {:ok, :all} = Minga.Config.Options.set(options, :agent_tool_approval, :all)

      client = fn _model, messages, opts ->
        with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, opts) do
          count = :counters.get(call_count, 1)
          :counters.add(call_count, 1, 1)

          chunks =
            case count do
              0 ->
                send(test_pid, {:first_turn_request, self()})

                receive do
                  :finish_first_turn -> :ok
                after
                  Application.fetch_env!(:ex_unit, :assert_receive_timeout) ->
                    raise "the test did not release the first provider request"
                end

                [
                  ReqLLM.StreamChunk.tool_call("read_file", %{"path" => "test.txt"}, %{
                    id: "tc_1",
                    index: 0
                  }),
                  ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
                ]

              1 ->
                [
                  ReqLLM.StreamChunk.text("first turn done"),
                  ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
                ]

              2 ->
                prompt = messages |> Enum.reverse() |> Enum.find(&(&1.role == :user))
                send(test_pid, {:queued_turn_request, prompt})

                [
                  ReqLLM.StreamChunk.tool_call("read_file", %{"path" => "test.txt"}, %{
                    id: "tc_2",
                    index: 0
                  }),
                  ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
                ]

              _ ->
                [
                  ReqLLM.StreamChunk.text("follow-up done"),
                  ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
                ]
            end

          build_stream_response(chunks)
        end
      end

      tools = MingaAgent.Tools.all(project_root: dir)

      session =
        start_test_session(
          provider: Native,
          start_job_owner?: false,
          options_server: options,
          credentials_snapshot_fn: fn -> MingaAgent.Credentials.snapshot(credential_opts) end,
          provider_opts: [
            model: "openai:gpt-6.1-sol",
            model_resolver_opts: resolver_opts,
            credential_opts: credential_opts,
            project_root: dir,
            llm_client: client,
            tools: tools,
            config: agent_config([])
          ]
        )

      assert :ok = Session.subscribe(session)

      assert :ok = Session.set_tool_trust(session, "read_file", :turn)
      assert :ok = Session.send_prompt(session, "Read test.txt")
      assert_receive {:first_turn_request, worker}
      assert %{active_request_id: first_request} = Session.metadata(session)
      assert is_binary(first_request)
      assert {:queued, :follow_up} = Session.queue_follow_up(session, "next turn")
      send(worker, :finish_first_turn)

      assert_receive {:agent_event, ^session, {:tool_auto_approved, "tc_1", "read_file", :turn}}
      assert_receive {:agent_event, ^session, :turn_completed}

      assert_receive {:queued_turn_request,
                      %ReqLLM.Message{content: [%ReqLLM.Message.ContentPart{text: "next turn"}]}}

      assert_receive {:agent_event, ^session,
                      {:approval_pending,
                       %Public{
                         target: %Target{tool_call_id: "tc_2", request_id: next_request} = target,
                         name: "read_file",
                         args: %{"path" => "test.txt"}
                       }}}

      refute_received {:agent_event, ^session, {:tool_auto_approved, "tc_2", "read_file", _scope}}
      refute next_request == first_request
      assert %{active_request_id: ^next_request} = Session.metadata(session)
      assert Session.list_tool_trust(session) == %{}

      assert :ok = Session.respond_to_approval(session, target, :approve)
      assert_receive {:agent_event, ^session, :turn_completed}
      assert_receive {:agent_event, ^session, {:status_changed, :idle}}
      assert Session.status(session) == :idle

      results =
        for {:tool_call, %{id: id, name: "read_file", status: :complete, result: result}} <-
              Session.messages(session),
            do: {id, result}

      assert [{"tc_1", first}, {"tc_2", second}] = results
      assert first =~ "file contents"
      assert second =~ "file contents"
    end

    test "turn trust clears on errors" do
      session = start_subscribed_session()
      assert :ok = Session.set_tool_trust(session, "shell", :turn)

      send_provider_event(session, %Event.Error{message: "boom"})

      assert Session.list_tool_trust(session) == %{}
    end

    test "duplicate provider errors are not appended twice" do
      session = start_subscribed_session()

      send_provider_event(session, %Event.Error{message: "boom"})
      send_provider_event(session, %Event.Error{message: "boom"})

      errors =
        Session.messages(session)
        |> Enum.filter(&match?({:system, "boom", :error}, &1))

      assert Enum.count(errors) == 1
    end

    test "revoke_tool_trust removes one or all entries" do
      session = start_subscribed_session()
      assert :ok = Session.set_tool_trust(session, "shell", :session)
      assert :ok = Session.set_tool_trust(session, "read_file", :turn)

      assert :ok = Session.revoke_tool_trust(session, "shell")
      assert Session.list_tool_trust(session) == %{"read_file" => :turn}

      assert :ok = Session.revoke_tool_trust(session, :all)
      assert Session.list_tool_trust(session) == %{}
    end

    test "new_session clears session trust" do
      session = start_subscribed_session()
      assert :ok = Session.set_tool_trust(session, "shell", :session)

      assert :ok = Session.new_session(session)

      assert Session.list_tool_trust(session) == %{}
    end

    test "respond_to_approval with no pending returns error" do
      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())
      send_approval(session)
      target = approval_target(session)
      assert :ok = Session.respond_to_approval(session, target, :approve)
      assert_receive {:tool_approval_response, "tc1", :approve}

      assert {:error, :no_pending_approval} =
               Session.respond_to_approval(session, target, :approve)
    end

    test "abort clears pending approval" do
      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())
      send_approval(session)
      target = approval_target(session)

      :ok = Session.abort(session)

      assert_receive {:tool_approval_response, "tc1", :reject}

      assert_receive {:agent_event, ^session, {:approval_resolved, ^target, :interrupted}}

      assert {:error, :stale_request} =
               Session.respond_to_approval(session, target, :approve_session)

      assert Session.editor_snapshot(session).pending_approval == nil
      assert Session.list_tool_trust(session) == %{}
      refute_received {:tool_approval_response, "tc1", _}
      refute_received {:agent_event, ^session, {:approval_resolved, _, _}}
    end
  end

  describe "non-Stop approval retirement" do
    for {operation, status, stale_reason} <- [
          {:plan, :plan, :no_pending_approval},
          {:provider_death, :error, :stale_request},
          {:completion, :idle, :stale_request},
          {:incomplete_completion, :error, :stale_request},
          {:reset, :idle, :stale_session},
          {:restore, :idle, :stale_session}
        ] do
      @tag :tmp_dir
      test "#{operation} retires only an admitted original approval once", %{tmp_dir: dir} do
        operation = unquote(operation)
        expected_status = unquote(status)
        stale_reason = unquote(stale_reason)

        for waiting? <- [false, true] do
          session =
            start_test_session(
              provider: Minga.Test.SessionContinuationProvider,
              provider_opts: [test_pid: self()],
              session_store_dir: dir,
              provider_restart_backoff_base_ms: 30_000,
              provider_restart_backoff_max_ms: 30_000
            )

          assert :ok = Session.subscribe(session)
          assert :ok = Session.send_prompt(session, "inspect")
          assert_receive {:continuation_request, request}
          send_provider_event(session, %Event.AgentStart{})
          original_id = Session.session_id(session)
          target = Target.new(original_id, request.request_id, "interrupted-call")
          restored_id = "restore-#{original_id}"

          if unquote(operation == :restore) do
            assert :ok =
                     SessionStore.save(
                       %{
                         id: restored_id,
                         timestamp: "2026-01-01T00:00:00Z",
                         model_name: "test-model",
                         provider_name: "test",
                         messages: [{:user, "restored"}],
                         continuation: MingaAgent.Session.Continuation.new(),
                         usage: %MingaAgent.TurnUsage{}
                       },
                       dir
                     )
          end

          if waiting? do
            send_provider_event(session, %Event.ToolApproval{
              tool_call_id: "interrupted-call",
              name: "shell",
              args: %{"command" => "pwd"},
              reply_to: self()
            })

            assert_receive {:agent_event, ^session,
                            {:approval_pending, %Public{target: ^target} = public}}

            assert Session.editor_snapshot(session).pending_approval === public
            assert Session.editor_snapshot(session).display_status == :approval_waiting
          end

          assert :ok = interrupt_via(operation, session, request, restored_id)

          if waiting? do
            assert_receive {:tool_approval_response, "interrupted-call", :reject}

            assert_receive {:agent_event, ^session, {:approval_resolved, ^target, :interrupted}}

            assert {:error, ^stale_reason} =
                     Session.respond_to_approval(session, target, :approve_session)
          end

          snapshot = Session.editor_snapshot(session)
          assert snapshot.pending_approval == nil
          assert snapshot.status == expected_status
          assert snapshot.display_status == expected_status
          assert Session.list_tool_trust(session) == %{}
          refute_received {:tool_approval_response, "interrupted-call", _decision}
          refute_received {:agent_event, ^session, {:approval_resolved, _target, _resolution}}
          refute_received {:agent_event, ^session, {:tool_ended, %Event.ToolEnd{}}}

          if unquote(operation == :provider_death) do
            assert :ok = Session.abort(session)
          else
            assert :ok = interrupt_via(operation, session, request, restored_id)
          end

          refute_received {:tool_approval_response, "interrupted-call", _decision}
          refute_received {:agent_event, ^session, {:approval_resolved, _target, _resolution}}
          assert Session.editor_snapshot(session).pending_approval == nil
          assert Session.list_tool_trust(session) == %{}
        end
      end
    end

    test "AgentEnd retires approvals while an outstanding tool result can still complete the turn" do
      session =
        start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())

      assert :ok = Session.send_prompt(session, "run tools")
      assert_receive {:continuation_request, request}
      send_provider_event(session, %Event.AgentStart{})

      send_provider_event(session, %Event.ToolStart{
        tool_call_id: "active-tool",
        name: "read_file",
        args: %{"path" => "README.md"}
      })

      assert_receive {:agent_event, ^session, {:tool_started, %Event.ToolStart{}}}

      send_provider_event(session, %Event.ToolApproval{
        tool_call_id: "approval-call",
        name: "shell",
        args: %{"command" => "pwd"},
        reply_to: self()
      })

      assert_receive {:agent_event, ^session, {:approval_pending, %Public{target: target}}}

      outcome =
        MingaAgent.Session.Outcome.new(
          request,
          Enum.concat(request.messages, [ReqLLM.Context.assistant("finished")])
        )

      send_provider_event(session, %Event.AgentEnd{outcome: outcome})
      assert_receive {:tool_approval_response, "approval-call", :reject}
      assert Session.status(session) == :tool_executing

      assert {:error, :no_pending_approval} =
               Session.respond_to_approval(session, target, :approve)

      send_provider_event(session, %Event.AgentEnd{})

      send_provider_event(session, %Event.ToolEnd{
        tool_call_id: "active-tool",
        name: "read_file",
        outcome: :complete,
        result: "known result"
      })

      assert_receive {:agent_event, ^session,
                      {:tool_ended,
                       %Event.ToolEnd{tool_call_id: "active-tool", result: "known result"}}}

      assert Session.status(session) == :idle
    end
  end

  defp interrupt_via(:plan, session, _request, _record), do: Session.enter_plan(session)
  defp interrupt_via(:reset, session, _request, _record), do: Session.new_session(session)

  defp interrupt_via(:restore, session, _request, record),
    do: Session.load_session(session, record)

  defp interrupt_via(:completion, session, request, _record) do
    outcome =
      MingaAgent.Session.Outcome.new(
        request,
        request.messages ++ [ReqLLM.Context.assistant("finished")]
      )

    send_provider_event(session, %Event.AgentEnd{outcome: outcome})
  end

  defp interrupt_via(:incomplete_completion, session, _request, _record) do
    send_provider_event(session, %Event.AgentEnd{})
  end

  defp interrupt_via(:provider_death, session, _request, _record) do
    Process.exit(Session.get_provider(session), :kill)
    assert_receive {:agent_event, ^session, {:status_changed, :error}}
    :ok
  end
end
