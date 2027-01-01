defmodule MingaAgent.Session.ContextReservationTest do
  @moduledoc "A native session compacts between tool rounds instead of running out of context."

  use MingaAgent.Test.PrefixSessionCase, async: true

  alias Minga.Config.Options
  alias Minga.Test.Call
  alias MingaAgent.Compaction
  alias MingaAgent.ProjectView
  alias MingaAgent.WorkingFolder
  alias MingaAgent.Session
  alias MingaAgent.Session.JobNotice
  alias MingaAgent.SessionStore
  alias MingaAgent.Tools.JobOwner

  # Runs background jobs in the BEAM, so these tests start no OS processes.
  defmodule InstantBackend do
    @moduledoc false
    @behaviour MingaAgent.Tools.ProcessBackend

    @impl true
    def find(_pattern, _path, _opts, _exec_opts), do: {:error, "unsupported"}

    @impl true
    def grep(_pattern, _path, _opts, _exec_opts), do: {:error, "unsupported"}

    @impl true
    def shell(command, _cwd, _timeout_secs, opts) do
      Keyword.fetch!(opts, :on_exit_status).(0)
      {:ok, "ran #{command}"}
    end
  end

  test "a tool round that passes the threshold stops, compacts, and resumes without rerunning the tool",
       context do
    install_write_tool(context)
    session = start_session(context)
    leave_no_room(context, session)

    assert :ok = Session.send_prompt(session, "write the file")
    assert_receive {:transport_request, 1, _messages, _options}

    # The OpenAI route asks for a server compaction first; when the provider fails it, the next
    # model request is the portable summary, not the next turn.
    assert_receive {:server_compaction_request, _messages}
    assert_receive {:transport_request, 2, summary_request, _options}
    assert [%{role: :system} = system | _] = summary_request
    assert hd(system.content).text =~ "context summarization assistant"

    # The resumed request carries the summary and the completed tool result, then asks to continue.
    assert_receive {:transport_request, 3, resumed, _options}
    assert Enum.any?(resumed, &Compaction.entry/1)
    assert Enum.count(resumed, &match?(%{role: :tool, tool_call_id: "prefix-call"}, &1)) == 1
    assert hd(List.last(resumed).content).text =~ "Continue the work from where it stopped"

    await_finished(session)

    # The tool ran once.
    assert File.read!(Path.join(context.project, "effect.txt")) == "written\n"
    refute_received {:transport_request, 4, _messages, _options}
  end

  test "a task that compacts between rounds settles once, as done, when the resumed request ends",
       context do
    install_write_tool(context)
    File.write!(Path.join(context.project, "mix.exs"), "")
    launch = context.project |> WorkingFolder.at() |> WorkingFolder.pin_launch()
    {:ok, view} = ProjectView.direct(context.project, launch_folder: launch)

    session =
      start_session(context,
        provider_opts: [project_view: view, working_folder: WorkingFolder.at(context.project)]
      )

    leave_no_room(context, session)

    call = Session.request_task_prompt(session, "write the file", "handle", launch)
    assert {:reply, :ok} = :gen_server.receive_response(call, wait_timeout())
    assert_receive {:task_turn_accepted, ^session, "handle", id}
    assert_receive {:transport_request, 3, _resumed, _options}

    assert_receive {:task_turn_completed, ^session, "handle", ^id,
                    {:done, text, _tools, _checks, _}}

    assert text =~ "finished"

    # The turn has ended, so once the provider and then the session have handled everything sent to them,
    # nothing is left that could settle the task a second time.
    assert Session.editor_snapshot(session).status == :idle
    Call.state(Session.get_provider(session))
    Call.state(session)
    refute_received {:task_turn_completed, ^session, "handle", _id, _result}
  end

  test "a compaction between tool rounds that fails still resumes once, on the history as it was",
       context do
    install_write_tool(context)
    session = start_session(context, fail_transport: 2)
    leave_no_room(context, session)

    assert :ok = Session.send_prompt(session, "write the file")
    assert_receive {:transport_request, 2, _summary_request, _options}
    assert_receive {:transport_request, 3, resumed, _options}
    refute Enum.any?(resumed, &Compaction.entry/1)
    assert Enum.count(resumed, &match?(%{role: :tool, tool_call_id: "prefix-call"}, &1)) == 1

    await_finished(session)
    assert File.read!(Path.join(context.project, "effect.txt")) == "written\n"

    assert Enum.any?(Session.messages(session), fn
             {:system, "Compaction failed" <> _, :error} -> true
             _other -> false
           end)
  end

  test "Stop during a compaction between tool rounds stops the task instead of resuming it",
       context do
    install_write_tool(context)
    session = start_session(context, hold_transport: 2)
    leave_no_room(context, session)

    assert :ok = Session.send_prompt(session, "write the file")
    assert_receive {:transport_request, 2, _summary_request, _options}
    assert :ok = Session.abort(session)

    assert Enum.any?(Session.messages(session), fn
             {:system, "Compaction was cancelled." <> _, :error} -> true
             _other -> false
           end)

    # Stop settles the held turn before it returns, so the session is idle and has asked for no resumed request.
    assert Session.editor_snapshot(session).status == :idle
    Call.state(Session.get_provider(session))
    refute_received {:transport_request, 3, _messages, _options}
    assert File.read!(Path.join(context.project, "effect.txt")) == "written\n"
  end

  test "a background job that ends during a compaction between rounds waits until the task has resumed",
       context do
    install_write_tool(context)
    session = start_session(context, hold_transport: 2)
    leave_no_room(context, session)

    assert :ok = Session.send_prompt(session, "write the file")
    assert_receive {:transport_request, 2, _summary_request, _options}

    # The job settles while the turn is held: no host turn may start on it.
    :ok = :sys.install(session, {:job_settlement, &observe_job_settlement/3, self()})
    spec = %{command: "make build", cwd: context.project, background?: true, timeout_secs: 30}
    {:ok, record, owner} = Session.admit_job(session, spec)

    assert :ok =
             JobOwner.start_background(owner, record, process_backend: __MODULE__.InstantBackend)

    assert_receive {:job_settling, ^session, _job_id}
    Call.state(session)
    refute_received {:transport_request, 3, _messages, _options}

    %{compaction: %{task: summary_task}} = Call.state(session)
    send(summary_task.pid, :release_transport)

    # The compaction is installed and the task resumes; the notice is delivered once afterwards.
    assert_receive {:transport_request, 3, resumed, _options}
    assert Enum.any?(resumed, &Compaction.entry/1)
    assert hd(List.last(resumed).content).text =~ "Continue the work from where it stopped"

    assert_receive {:transport_request, 4, notified, _options}
    assert Enum.count(notified, &JobNotice.notice?/1) == 1
    assert Enum.any?(notified, &Compaction.entry/1)
  end

  test "a queued prompt reports working again after the conversation is compacted", context do
    session = start_session(context, tool_call?: false, hold_transport: [1, 2, 3])
    leave_no_room(context, session)

    assert :ok = Session.send_prompt(session, "first task")
    assert_receive {:transport_held, 1, first_transport}
    assert_receive {:agent_event, ^session, {:display_status_changed, :thinking}}
    %{id: record_id, active_request_id: first_request_id} = Session.metadata(session)
    assert {:queued, :follow_up} = Session.queue_follow_up(session, "the queued task")
    send(first_transport, :release_transport)

    assert_receive {:transport_request, 2, summary_request, _options}
    assert hd(hd(summary_request).content).text =~ "context summarization assistant"
    assert_receive {:transport_held, 2, summary_transport}
    assert_receive {:agent_event, ^session, {:status_changed, :idle}}

    # Only an idle display event after the queued reply should satisfy the last assertion.
    receive do
      {:agent_event, ^session, {:display_status_changed, :idle}} -> :ok
    after
      0 -> :ok
    end

    send(summary_transport, :release_transport)

    assert_receive {:transport_request, 3, queued, _options}
    assert Enum.any?(queued, &Compaction.entry/1)
    assert hd(List.last(queued).content).text == "the queued task"
    assert_receive {:transport_held, 3, queued_transport}

    assert %{status: :thinking, active_request_id: queued_request_id} = Session.metadata(session)
    assert queued_request_id != first_request_id
    assert_received {:agent_event, ^session, {:display_status_changed, :thinking}}

    assert_received {:agent_event, ^session,
                     {:stop_target_changed, {^record_id, ^queued_request_id}}}

    assert_received {:agent_event, ^session,
                     {:queue_target_changed, {^record_id, ^queued_request_id, _next}}}

    assert Session.get_queued_messages(session) == {[], []}

    assert {:ok,
            %{
              pending_inputs: {_next, [], [], _receipts},
              continuation: %{active_request: %{request_id: ^queued_request_id}}
            }} = SessionStore.load(record_id, context.store_dir)

    send(queued_transport, :release_transport)
    assert_receive {:agent_event, ^session, {:display_status_changed, :idle}}
    await_finished(session)
  end

  defp observe_job_settlement(test_pid, {:in, {:job_settled, id, _epoch, _, _, _}}, _state) do
    send(test_pid, {:job_settling, self(), id})
    test_pid
  end

  defp observe_job_settlement(test_pid, _event, _state), do: test_pid

  # Leaves almost no room, so the request after the first tool round passes the threshold.
  defp leave_no_room(context, session) do
    window = Call.state(session).model_selection.policy.limits.context

    assert {:ok, _} =
             Options.set(context.options_name, :agent_compaction_reserve_tokens, window - 50)

    assert {:ok, _} = Options.set(context.options_name, :agent_compaction_keep_recent_tokens, 1)
  end

  # The yielded request and the compaction each save a boundary before the resumed turn finishes.
  defp await_finished(session) do
    assert_receive {:agent_event, ^session, {:resumable_boundary, _boundary}}

    if Session.editor_snapshot(session).status != :idle, do: await_finished(session)
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
