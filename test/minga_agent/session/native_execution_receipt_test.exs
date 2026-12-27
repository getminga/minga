defmodule MingaAgent.Session.NativeExecutionReceiptTest do
  use MingaAgent.Test.PrefixSessionCase, async: true

  alias Minga.Buffer.CancellationGate
  alias Minga.Buffer.ControllableFileSystem
  alias Minga.Buffer.FileMutation
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Test.Call
  alias Minga.Test.HandledObserver
  alias MingaAgent.Event
  alias MingaAgent.ProjectView
  alias MingaAgent.Session
  alias MingaAgent.Session.FileChange
  alias MingaAgent.SessionStore
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Spec
  alias MingaAgent.ToolCall
  alias ReqLLM.StreamChunk

  @moduletag :share_null_journal
  @moduletag :share_artifact_runtime

  defmodule ShellResultBackend do
    @moduledoc false
    @behaviour MingaAgent.Tools.ProcessBackend

    @impl true
    def find(_pattern, _path, _opts, _exec_opts), do: {:error, "unsupported"}

    @impl true
    def grep(_pattern, _path, _opts, _exec_opts), do: {:error, "unsupported"}

    @impl true
    def shell("mix test test/retry_test.exs", _cwd, _timeout_secs, opts) do
      Keyword.fetch!(opts, :on_exit_status).(2)
      {:ok, "Result: 3/4 passed\nFailed: 1 test\n[exit code: 2]"}
    end

    def shell("printf preview; exit 0", _cwd, _timeout_secs, opts) do
      Keyword.fetch!(opts, :on_data).("command preview")
      Keyword.fetch!(opts, :on_exit_status).(0)
      {:error, :disk_full}
    end
  end

  test "stop reports earlier committed workspace edits and never writes the waiting file or later files",
       context do
    paths = Enum.map(["z-first.txt", "b-wait.txt", "a-last.txt"], &Path.join(context.project, &1))
    [first, waiting, last] = paths
    Enum.each(paths, &File.write!(&1, "old\n"))

    buffers =
      for path <- paths, into: %{} do
        {path,
         start_supervised!(Supervisor.child_spec({BufferProcess, file_path: path}, id: path))}
      end

    buffer = Map.fetch!(buffers, waiting)
    assert {:ok, 0} = Minga.Buffer.set_option(buffer, :auto_save_delay_ms, 0)
    :ok = Minga.Buffer.replace_content(buffer, "old\nhuman edit\n", :user)

    documents =
      Enum.map(paths, fn path ->
        %Minga.LSP.WorkspaceEdit.Document{
          path: path,
          uri: "file://#{path}",
          version: nil,
          edits: [
            %{
              "range" => %{
                "start" => %{"line" => 0, "character" => 0},
                "end" => %{"line" => 0, "character" => 3}
              },
              "newText" => "new"
            }
          ]
        }
      end)

    observed =
      Map.new(documents, fn %{path: path, uri: uri} ->
        buffer = Map.fetch!(buffers, path)
        {uri, Minga.LSP.Client.OpenDocument.open(uri, buffer, Minga.Buffer.text_snapshot(buffer))}
      end)

    spec =
      Spec.new!(
        source: :config,
        name: "fixture_rename",
        description: "Apply one ordered workspace edit",
        parameter_schema: %{},
        approval_level: :auto,
        capabilities: [:lsp_mutate],
        context_requirements: [:tool_context],
        build: fn tool_context ->
          fn _args ->
            {:ok, result} =
              MingaAgent.Tools.WorkspaceEditApplier.apply(
                documents,
                observed,
                :utf16,
                tool_context
              )

            {:ok, Enum.join(MingaAgent.Tools.WorkspaceEditApplier.file_report(result), "\n")}
          end
        end
      )

    session =
      start_session(context,
        tool_calls: [{"fixture_rename", %{}, "rename"}],
        provider_opts: [tools: [spec]],
        session_opts: [start_job_owner?: false]
      )

    assert :ok = Session.send_prompt(session, "Rename all three files")

    assert_receive {:agent_event, ^session, {:tool_waiting_for_save, "rename", "b-wait.txt"}}

    assert File.read!(first) == "new\n"
    assert File.read!(waiting) == "old\n"
    assert File.read!(last) == "old\n"

    assert %{stop_target: target} = Session.editor_snapshot(session)
    assert :ok = Session.stop_turn(session, target)
    assert :ok = Minga.Buffer.save(buffer)

    assert {:tool_call, %{status: :cancelled, result: report}} =
             Enum.find(Session.messages(session), &match?({:tool_call, %{id: "rename"}}, &1))

    assert report =~ "Written: z-first.txt\n  Not written: b-wait.txt, a-last.txt"

    assert saved_tool_result(context, session, "rename").metadata.minga_effect_status ==
             :partially_executed

    assert File.read!(first) == "new\n"
    assert File.read!(waiting) == "old\nhuman edit\n"
    assert File.read!(last) == "old\n"
  end

  defp trace_settlement(session) do
    Code.ensure_loaded!(MingaAgent.Session.LiveEffects)
    trace = :trace.session_create(__MODULE__, self(), [])

    1 =
      :trace.function(trace, {MingaAgent.Session.LiveEffects, :settle_claimed, 1}, true, [:global])

    1 = :trace.process(trace, session, true, [:call])
    trace
  end

  test "Stop waits for the admitted ordinary write, then persists its actual receipt", context do
    file = target(context)
    File.write!(file, "before\n")
    owner = self()

    start_supervised!(
      {BufferProcess,
       file_path: file,
       persistence_file_system: ControllableFileSystem,
       persistence_file_system_options: [controller: owner]}
    )

    revision = Minga.Buffer.FileMutation.revision("before\n", nil, {:project_view, file})

    args = %{
      "path" => "effect.txt",
      "mode" => "replace",
      "content" => "after\n",
      "expected_revision" => revision
    }

    session =
      start_session(context,
        tool_calls: [{"write_file", args, "file-in-flight"}],
        session_opts: [start_job_owner?: false]
      )

    assert :ok = Session.send_prompt(session, "Write the file")
    assert_receive {:local_save_before_commit, committer, _temporary, _destination}
    assert File.read!(file) == "before\n"

    trace = trace_settlement(session)

    try do
      assert %{stop_target: target} = Session.editor_snapshot(session)
      stop = Session.request_stop_turn(session, target)

      assert_receive {:trace, ^session, :call,
                      {MingaAgent.Session.LiveEffects, :settle_claimed, [_]}}

      assert :timeout = :gen_server.wait_response(stop, 0)
      send(committer, :continue_local_save_commit)
      assert {:reply, :ok} = :gen_server.wait_response(stop, wait_timeout())
      assert File.read!(file) == "after\n"
      result = saved_tool_result(context, session, "file-in-flight")
      assert result.metadata.minga_effect_status == :partially_executed
      assert Enum.map_join(result.content, "", & &1.text) =~ "Written: effect.txt"
    after
      :trace.session_destroy(trace)
      send(committer, :continue_local_save_commit)
    end
  end

  test "an admitted file commit stays visible after its running Session dies", context do
    file = target(context)
    File.write!(file, "before\n")

    buffer =
      start_supervised!(
        {BufferProcess,
         file_path: file,
         persistence_file_system: ControllableFileSystem,
         persistence_file_system_options: [controller: self()]}
      )

    args = %{
      "path" => "effect.txt",
      "mode" => "replace",
      "content" => "after\n",
      "expected_revision" => FileMutation.revision("before\n", nil, {:project_view, file})
    }

    opts =
      native_session_options(context,
        tool_calls: [{"write_file", args, "orphaned-write"}],
        session_opts: [persist?: false, start_job_owner?: false]
      )

    session = start_supervised!({Session, opts}, restart: :temporary)
    task = Session.session_id(session)
    assert :ok = Session.send_prompt(session, "Write the file")
    assert_receive {:local_save_before_commit, committer, _temporary, ^file}

    try do
      assert %{stop_target: {^task, _request}} = Session.editor_snapshot(session)
      assert session in CancellationGate.task_sessions(task)
      monitor = Process.monitor(session)
      Process.exit(session, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^session, :killed}

      key = make_ref()
      {:ok, partition} = Registry.register(CancellationGate.Registry, key, nil)
      Registry.unregister(CancellationGate.Registry, key)
      HandledObserver.await_any([partition], fn -> CancellationGate.task_sessions(task) == [] end)

      assert {:ok, halt} = CancellationGate.begin_task_halt(task)

      try do
        assert CancellationGate.file_commit_pending?(halt)
        assert File.read!(file) == "before\n"
      after
        CancellationGate.end_task_halt(halt)
      end
    after
      send(committer, :continue_local_save_commit)
    end

    assert BufferProcess.content(buffer) == "after\n"
    assert File.read!(file) == "after\n"
  end

  test "Stop reports a lost commit receipt as unconfirmed even when the file was written",
       context do
    file = target(context)
    File.write!(file, "before\n")

    buffer =
      start_supervised!(
        {BufferProcess,
         file_path: file,
         persistence_file_system: ControllableFileSystem,
         persistence_file_system_options: [controller: self(), fail_at: :commit_receipt]}
      )

    args = %{
      "path" => "effect.txt",
      "mode" => "replace",
      "content" => "after\n",
      "expected_revision" =>
        Minga.Buffer.FileMutation.revision("before\n", nil, {:project_view, file})
    }

    session =
      start_session(context,
        tool_calls: [{"write_file", args, "lost-receipt"}],
        session_opts: [start_job_owner?: false]
      )

    assert :ok = Session.send_prompt(session, "Write the file")
    assert_receive {:local_save_before_commit, committer, _, _}
    assert %{stop_target: target} = Session.editor_snapshot(session)
    trace = trace_settlement(session)

    try do
      stop = Session.request_stop_turn(session, target)

      assert_receive {:trace, ^session, :call,
                      {MingaAgent.Session.LiveEffects, :settle_claimed, [_]}}

      send(committer, :continue_local_save_commit)
      assert {:reply, :ok} = :gen_server.wait_response(stop, wait_timeout())
      assert File.read!(file) == "after\n"
      assert Minga.Buffer.file_path(buffer) == file

      result = saved_tool_result(context, session, "lost-receipt")
      assert result.metadata.minga_effect_status == :indeterminate
      report = Enum.map_join(result.content, "", & &1.text)
      assert report =~ "Written: none\n  Not written: none\n  Unconfirmed files: effect.txt"
    after
      :trace.session_destroy(trace)
      send(committer, :continue_local_save_commit)
    end
  end

  test "a tool awaiting a vanished write owner saves an indeterminate result", context do
    file = target(context)
    File.write!(file, "before\n")

    buffer =
      start_supervised!(
        {BufferProcess,
         file_path: file,
         persistence_file_system: ControllableFileSystem,
         persistence_file_system_options: [controller: self()]}
      )

    args = %{
      "path" => "effect.txt",
      "mode" => "replace",
      "content" => "after\n",
      "expected_revision" =>
        Minga.Buffer.FileMutation.revision("before\n", nil, {:project_view, file})
    }

    session =
      start_session(context,
        tool_calls: [{"write_file", args, "vanished-owner"}],
        session_opts: [start_job_owner?: false]
      )

    assert :ok = Session.send_prompt(session, "Write the file")
    assert_receive {:local_save_before_commit, committer, _, _}
    commit_monitor = Process.monitor(committer)

    try do
      Process.exit(buffer, :kill)
      await_idle(session)

      result = saved_tool_result(context, session, "vanished-owner")
      assert result.metadata.minga_effect_status == :indeterminate
      report = Enum.map_join(result.content, "", & &1.text)
      assert report =~ "Could not confirm whether the write"
      assert report =~ "Written: none\n  Not written: none\n  Unconfirmed files: effect.txt"
    after
      send(committer, :continue_local_save_commit)
      assert_receive {:DOWN, ^commit_monitor, :process, ^committer, :normal}
    end
  end

  test "a tool worker exiting after its write cannot erase the owner's receipt", context do
    file = target(context)
    File.write!(file, "original\n")
    owner = self()
    expected = Minga.Buffer.FileMutation.revision("original\n", nil, {:project_view, file})

    spec =
      Spec.new!(
        source: :config,
        name: "fixture_write_then_exit",
        description: "Write before the tool worker exits",
        parameter_schema: %{},
        approval_level: :auto,
        capabilities: [:lsp_mutate],
        context_requirements: [:tool_context],
        build: fn tool_context ->
          fn _ ->
            {:ok, _receipt} =
              MingaAgent.Tool.Context.conditional_mutate(
                tool_context,
                file,
                expected,
                {:replace, "committed\n"}
              )

            send(owner, {:written_before_exit, self()})

            receive do
              :exit_after_write -> exit(:fixture_worker_failed)
            end
          end
        end
      )

    session =
      start_session(context,
        tool_calls: [{"fixture_write_then_exit", %{}, "exiting"}],
        provider_opts: [tools: [spec]],
        session_opts: [start_job_owner?: false]
      )

    assert :ok = Session.send_prompt(session, "Write this file")
    assert_receive {:written_before_exit, worker}
    assert File.read!(file) == "committed\n"
    Process.exit(worker, :kill)
    assert_receive {:agent_event, ^session, {:error, _message}}

    _snapshot = Session.editor_snapshot(session)

    result = saved_tool_result(context, session, "exiting")
    assert result.metadata.minga_effect_status == :partially_executed
    assert Enum.map_join(result.content, "", & &1.text) =~ "Written: effect.txt"
  end

  test "a live write and its recorded file change survive a Session and its provider exiting",
       context do
    path = Path.join(context.project, "buffer.txt")
    draft = Enum.map_join(1..40, &"draft #{&1}\n")
    File.write!(path, "original\n")
    {:ok, path} = Minga.Project.Root.canonical_path(path)
    {:ok, buffer} = start_supervised({BufferProcess, content: "original\n", file_path: path})
    {:ok, view} = ProjectView.direct(context.project)
    owner = self()
    revision = FileMutation.revision("original\n", nil, {:project_view, path})

    client = fn model, messages, options ->
      with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, options) do
        chunks =
          case List.last(messages) do
            %{role: :user, content: parts} ->
              contents = Enum.map_join(parts, "", & &1.text)
              id = if contents == "original\n", do: "no-op", else: "write"
              writer_chunks(contents, revision, id)

            %{role: :tool, tool_call_id: "write"} ->
              send(owner, :file_written_round_waiting)

              receive do
                :continue -> [StreamChunk.text("finished")]
              after
                wait_timeout() -> exit(:write_round_not_released)
              end

            _ ->
              [StreamChunk.text("finished")]
          end

        stream_response(model, chunks)
      end
    end

    debug = fn
      acc,
      {:in,
       {:"$gen_call", _, {:complete_tool_effect, _, _, _, _, %{path: ^path}, _counts} = call}},
      _ ->
        send(owner, {:mutation_completion, call})
        acc

      acc, {:in, {:agent_provider_event, _, %Event.ToolFileChanged{path: ^path}}}, _ ->
        send(owner, {:file_preview_waiting, self()})

        receive do
          :release_file_preview -> acc
        after
          wait_timeout() -> exit(:file_preview_not_released)
        end

      acc, _, _ ->
        acc
    end

    session =
      start_session(context,
        provider_opts: [project_view: view, llm_client: client],
        session_opts: [start_job_owner?: false]
      )

    assert :ok = Session.send_prompt(session, "original\n")

    assert_receive {:agent_event, ^session,
                    {:tool_ended, %Event.ToolEnd{tool_call_id: "no-op", outcome: :complete}}}

    await_live_turn(session)
    assert :ok = :sys.install(session, {debug, nil})
    record_id = Session.session_id(session)

    assert :ok = Session.send_prompt(session, draft)
    assert_receive {:file_preview_waiting, ^session}

    # The file change notification is held before sampling, not before saving the outcome.
    saved =
      try do
        assert {:ok, saved} =
                 SessionStore.load(record_id, context.store_dir,
                   artifact_runtime: context.runtime
                 )

        assert {:tool_call, %ToolCall{status: :complete, diff_counts: {0, 0}, source: nil}} =
                 Enum.find(saved.messages, &match?({:tool_call, %{id: "no-op"}}, &1))

        assert {:tool_call, %ToolCall{status: :complete, diff_counts: {40, 1}, preview: nil}} =
                 Enum.find(saved.messages, &match?({:tool_call, %{id: "write"}}, &1))

        saved
      after
        send(session, :release_file_preview)
      end

    assert_receive {:agent_event, ^session,
                    {:tool_ended, %Event.ToolEnd{tool_call_id: "write", is_error: false}}}

    assert_receive :file_written_round_waiting
    assert_receive {:mutation_completion, completion}
    backup = context.store_dir <> ".replay-backup"
    File.rename!(context.store_dir, backup)

    try do
      File.write!(context.store_dir, "snapshot writes are unavailable")
      assert :ok = Call.call(session, completion)
    after
      File.rm!(context.store_dir)
      File.rename!(backup, context.store_dir)
    end

    {:complete_tool_effect, request, checkpoint, call_id, message, change, counts} = completion
    identity = {request, checkpoint, call_id}
    expected_source = %{identity: identity, path: path}

    assert {:tool_call,
            %ToolCall{
              status: :complete,
              source: ^expected_source,
              diff_counts: {40, 1},
              preview: %{lines: lines}
            }} =
             Enum.find(
               Session.messages(session),
               &match?({:tool_call, %{id: "write"}}, &1)
             )

    assert Enum.any?(lines, &String.contains?(&1, "more changed lines are not shown"))

    conflicting = %{change | path: path <> ".other"}

    assert {:error, {:tool_outcome_persistence_failed, :file_change_identity_conflict}} =
             Call.call(
               session,
               {:complete_tool_effect, request, checkpoint, call_id, message, conflicting, counts}
             )

    assert {:ok, ^draft} = ProjectView.read_file(view, "buffer.txt")

    assert [%FileChange{identity: ^identity, path: ^path, before: before, after: after_content}] =
             saved.file_changes

    assert :ok = stop_supervised({:session, context.suffix})

    reopened =
      start_session(%{context | suffix: {context.suffix, :reopened}},
        session_opts: [start_job_owner?: false]
      )

    :ok = Session.subscribe(reopened)
    assert_receive {:agent_event, ^reopened, {:connection_changed, _initial}}
    assert :ok = Session.load_session(reopened, record_id)

    receive do
      {:agent_event, ^reopened, {:connection_changed, %{target: %{session_id: ^record_id}}}} ->
        :ok

      {:agent_event, ^reopened, :messages_changed} ->
        flunk("restored transcript was published before its connection target")
    after
      wait_timeout() -> flunk("restored connection target was not published")
    end

    assert {:tool_call,
            %ToolCall{status: :complete, source: ^expected_source, diff_counts: {40, 1}}} =
             Enum.find(
               Session.messages(reopened),
               &match?({:tool_call, %{id: "write"}}, &1)
             )

    %{connection: %{target: target}} = Session.editor_snapshot(reopened)
    assert {:ok, %{^path => 1}} = Session.changed_file_counts(target)
    assert {:ok, {"original\n", ^draft}} = Session.read_cumulative_file_change(target, path)

    assert {:error, :no_file_change} =
             Session.read_cumulative_file_change(target, path <> ".other")

    assert :ok = Session.load_session(reopened, record_id)
    assert {:error, :stale_target} = Session.read_cumulative_file_change(target, path)
    assert {:error, :stale_target} = Session.changed_file_counts(target)
    assert {:ok, artifacts} = Session.artifact_store(reopened)

    for {reference, expected} <- [{before, "original\n"}, {after_content, draft}] do
      assert {:ok, range} =
               MingaAgent.Tool.Output.Range.new(
                 :full,
                 :bytes,
                 0,
                 byte_size(expected),
                 byte_size(expected)
               )

      assert {:ok, %{bytes: ^expected}} =
               MingaAgent.ArtifactStore.fetch(artifacts, reference, range)
    end

    assert {:ok, ^draft} = ProjectView.read_file(view, "buffer.txt")
    assert File.read!(path) == draft
    assert Minga.Buffer.content(buffer) == draft
  end

  test "Talk saves exit, capture loss, and a test failure summary independently", context do
    tool_calls = [
      {"shell", %{"command" => "mix test test/retry_test.exs"}, "failed-tests"},
      {"shell", %{"command" => "printf preview; exit 0"}, "no-reference"}
    ]

    session =
      start_session(context,
        tool_calls: tool_calls,
        provider_opts: [process_backend: ShellResultBackend],
        hold_transport: 2
      )

    assert :ok = Session.send_prompt(session, "Run these commands")

    assert_receive {:agent_event, ^session,
                    {:tool_ended,
                     %Event.ToolEnd{
                       tool_call_id: "failed-tests",
                       outcome: :error,
                       result: test_result,
                       output: %Output{capture: :complete, job_verdict: {:failed, 2}}
                     }}}

    assert_receive {:agent_event, ^session,
                    {:tool_ended,
                     %Event.ToolEnd{
                       tool_call_id: "no-reference",
                       outcome: :complete,
                       is_error: false,
                       result: preview_result,
                       output: %Output{
                         capture: {:incomplete, :disk_full},
                         reference: nil,
                         job_verdict: {:completed, 0}
                       }
                     }}}

    assert preview_result =~
             "Command exited with status 0. Output capture is incomplete: disk full."

    assert preview_result =~ "command preview"

    assert_receive {:transport_held, 2, worker}

    assert {:ok, %{messages: messages}} =
             SessionStore.load(Session.session_id(session), context.store_dir,
               artifact_runtime: context.runtime
             )

    assert {:tool_call,
            %ToolCall{
              status: :error,
              result: ^test_result,
              failure_summary: "1 failure",
              output: %Output{capture: :complete}
            } = failed} = Enum.find(messages, &match?({:tool_call, %{id: "failed-tests"}}, &1))

    assert ToolCall.reconcile(failed, :error, nil, failed.result, failed.output).failure_summary ==
             "1 failure"

    assert {:tool_call,
            %ToolCall{
              status: :complete,
              is_error: false,
              result: ^preview_result,
              output: %Output{capture: {:incomplete, :disk_full}, reference: nil}
            }} = Enum.find(messages, &match?({:tool_call, %{id: "no-reference"}}, &1))

    send(worker, :release_transport)
    await_idle(session)
  end

  defp writer_chunks(contents, revision, id) do
    [
      StreamChunk.tool_call(
        "write_file",
        %{
          "path" => "buffer.txt",
          "mode" => "replace",
          "content" => contents,
          "expected_revision" => revision
        },
        %{id: id}
      ),
      StreamChunk.meta(%{finish_reason: :tool_use})
    ]
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
