defmodule MingaAgent.Session.NativeExecutionReceiptTest do
  use MingaAgent.Test.PrefixSessionCase, async: true

  import MingaEditor.CommandStateHelpers, only: [command_state: 1, settle_effects: 2]

  alias Minga.Buffer.ControllableFileSystem
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.FileMutation
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Config.Options
  alias Minga.Test.Call
  alias MingaAgent.Event
  alias MingaAgent.ProjectView
  alias MingaAgent.Session
  alias MingaAgent.SessionStore
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Spec
  alias MingaAgent.ToolApproval.Public
  alias MingaAgent.ToolCall
  alias MingaEditor.Commands.Editing
  alias MingaEditor.Effect.Outcome, as: EffectOutcome
  alias MingaEditor.EffectScheduler
  alias MingaEditor.PromptUI
  alias MingaEditor.Shell.Traditional.{NoticeWorkflow, RejectWorkflow, TaskRejectWrite}
  alias ReqLLM.StreamChunk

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

    def shell("exit " <> code, _cwd, _timeout_secs, opts) do
      status = String.to_integer(code)
      Keyword.fetch!(opts, :on_exit_status).(status)
      {:error, {:incomplete, :capture_byte_limit, "retained command output"}}
    end

    def shell("printf partial; exit 0", _cwd, _timeout_secs, opts) do
      Keyword.fetch!(opts, :on_exit_status).(0)
      {:error, {:incomplete, :session_disk_quota, "retained command output"}}
    end

    def shell("printf preview; exit " <> code, _cwd, _timeout_secs, opts) do
      status = String.to_integer(code)
      Keyword.fetch!(opts, :on_data).("command preview")
      Keyword.fetch!(opts, :on_exit_status).(status)
      {:error, :disk_full}
    end

    def shell("printf unobserved", _cwd, _timeout_secs, _opts),
      do: {:error, {:incomplete, :disk_full, "interrupted command output"}}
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
        provider_opts: [tools: [spec]]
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
       persistence_file_system: Minga.Buffer.ControllableFileSystem,
       persistence_file_system_options: [controller: owner]}
    )

    revision = Minga.Buffer.FileMutation.revision("before\n", nil, {:project_view, file})

    args = %{
      "path" => "effect.txt",
      "mode" => "replace",
      "content" => "after\n",
      "expected_revision" => revision
    }

    session = start_session(context, tool_calls: [{"write_file", args, "file-in-flight"}])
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

  test "reject refuses while a killed Session's write still owns another file's commit",
       context do
    file = target(context)
    File.write!(file, "before\n")

    writer =
      start_supervised!(
        {BufferProcess,
         file_path: file,
         persistence_file_system: ControllableFileSystem,
         persistence_file_system_options: [controller: self()]},
        id: :committing_file
      )

    args = %{
      "path" => "effect.txt",
      "mode" => "replace",
      "content" => "after\n",
      "expected_revision" => FileMutation.revision("before\n", nil, {:project_view, file})
    }

    opts = native_session_options(context, tool_calls: [{"write_file", args, "orphaned-write"}])
    session = start_supervised!({Session, opts}, restart: :temporary)
    task_id = Session.session_id(session)

    origin = Path.join(context.project, "offered.txt")
    File.write!(origin, "original\n")
    buffer = start_supervised!({BufferProcess, file_path: origin}, id: :offered_file)
    identity = {:buffer, origin}
    revision = FileMutation.revision("original\n", BufferProcess.version(buffer), identity)

    assert {:ok, _receipt} =
             BufferProcess.conditional_mutate(
               buffer,
               revision,
               {:replace, "agent edit\n"},
               identity,
               EditSource.minga(task_id, "earlier-write")
             )

    effects = start_supervised!({Task.Supervisor, []})
    scheduler = start_supervised!({EffectScheduler, task_supervisor: effects})
    :ok = EffectScheduler.attach(scheduler, self())
    prompt = open_task_reject(%{command_state(buffer) | effect_scheduler: scheduler})

    assert :ok = Session.send_prompt(session, "Write the other file")
    assert_receive {:local_save_before_commit, committer, _temporary, ^file}

    refused =
      try do
        monitor = Process.monitor(session)
        Process.exit(session, :kill)
        assert_receive {:DOWN, ^monitor, :process, ^session, :killed}
        refused = confirm_task_reject(prompt)
        assert NoticeWorkflow.message(refused) =~ "Nothing rejected: couldn't confirm"
        assert File.read!(origin) == "agent edit\n"
        assert File.read!(file) == "before\n"
        refused
      after
        send(committer, :continue_local_save_commit)
      end

    assert BufferProcess.content(writer) == "after\n"
    assert File.read!(file) == "after\n"
    rejected = refused |> open_task_reject() |> confirm_task_reject()
    assert NoticeWorkflow.message(rejected) == "Rejected 1 change"
    assert File.read!(origin) == "original\n"
  end

  defp open_task_reject(state) do
    scheduler = state.effect_scheduler
    state = Editing.execute(state, :undo_agent_session)

    assert_receive {:effect_result, ^scheduler,
                    %EffectOutcome{request: %{handler: RejectWorkflow}, value: {:completed, _}} =
                      outcome}

    assert :ok = EffectScheduler.claim(scheduler, outcome)
    {prompt, applied} = RejectWorkflow.apply(state, outcome)
    :ok = EffectScheduler.finalize(scheduler, applied)
    prompt
  end

  defp confirm_task_reject(state) do
    %{shell_runtime: %{state: %{modal: {:prompt, %{prompt_ui: ui}}}}} = state
    state |> PromptUI.activate(ui.generation, "Yes") |> settle_effects(TaskRejectWrite)
  end

  test "a lost write owner is unconfirmed, not reported as unwritten", context do
    file = target(context)
    File.write!(file, "before\n")

    buffer =
      start_supervised!(
        {BufferProcess,
         file_path: file,
         persistence_file_system: Minga.Buffer.ControllableFileSystem,
         persistence_file_system_options: [controller: self()]}
      )

    args = %{
      "path" => "effect.txt",
      "mode" => "replace",
      "content" => "after\n",
      "expected_revision" =>
        Minga.Buffer.FileMutation.revision("before\n", nil, {:project_view, file})
    }

    session = start_session(context, tool_calls: [{"write_file", args, "lost-owner"}])
    assert :ok = Session.send_prompt(session, "Write the file")
    assert_receive {:local_save_before_commit, committer, _, _}
    commit_monitor = Process.monitor(committer)
    assert %{stop_target: target} = Session.editor_snapshot(session)
    trace = trace_settlement(session)

    try do
      stop = Session.request_stop_turn(session, target)

      assert_receive {:trace, ^session, :call,
                      {MingaAgent.Session.LiveEffects, :settle_claimed, [_]}}

      Process.exit(buffer, :kill)
      assert {:reply, :ok} = :gen_server.wait_response(stop, wait_timeout())

      result = saved_tool_result(context, session, "lost-owner")
      assert result.metadata.minga_effect_status == :indeterminate
      report = Enum.map_join(result.content, "", & &1.text)
      assert report =~ "Written: none\n  Not written: none\n  Unconfirmed files: effect.txt"
    after
      :trace.session_destroy(trace)
      Process.exit(buffer, :kill)
      send(committer, :continue_local_save_commit)
      assert_receive {:DOWN, ^commit_monitor, :process, ^committer, :normal}
    end
  end

  test "Stop reports a lost commit receipt as unconfirmed even when the file was written",
       context do
    file = target(context)
    File.write!(file, "before\n")

    buffer =
      start_supervised!(
        {BufferProcess,
         file_path: file,
         persistence_file_system: Minga.Buffer.ControllableFileSystem,
         persistence_file_system_options: [controller: self(), fail_at: :commit_receipt]}
      )

    args = %{
      "path" => "effect.txt",
      "mode" => "replace",
      "content" => "after\n",
      "expected_revision" =>
        Minga.Buffer.FileMutation.revision("before\n", nil, {:project_view, file})
    }

    session = start_session(context, tool_calls: [{"write_file", args, "lost-receipt"}])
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
      assert Process.alive?(buffer)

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
         persistence_file_system: Minga.Buffer.ControllableFileSystem,
         persistence_file_system_options: [controller: self()]}
      )

    args = %{
      "path" => "effect.txt",
      "mode" => "replace",
      "content" => "after\n",
      "expected_revision" =>
        Minga.Buffer.FileMutation.revision("before\n", nil, {:project_view, file})
    }

    session = start_session(context, tool_calls: [{"write_file", args, "vanished-owner"}])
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
        provider_opts: [tools: [spec]]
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
    writer = file_writer_client("buffer.txt")

    client = fn model, messages, options ->
      case Enum.reverse(messages) do
        [%{role: :tool, name: "write_file"} | _] ->
          send(owner, :file_written_round_waiting)
          receive do: (:continue -> :ok)

        _ ->
          :ok
      end

      writer.(model, messages, options)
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
        provider_opts: [project_view: view, llm_client: client]
      )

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

        assert {:tool_call, %ToolCall{status: :complete, diff_counts: {40, 1}, preview: nil}} =
                 Enum.find(saved.messages, &match?({:tool_call, %{name: "write_file"}}, &1))

        saved
      after
        send(session, :release_file_preview)
      end

    assert_receive {:agent_event, ^session,
                    {:tool_ended, %Event.ToolEnd{name: "write_file", is_error: false}}}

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
               &match?({:tool_call, %{name: "write_file"}}, &1)
             )

    assert Enum.any?(lines, &String.contains?(&1, "more changed lines are not shown"))

    conflicting = %{change | path: path <> ".other"}

    assert {:error, {:tool_outcome_persistence_failed, :file_change_identity_conflict}} =
             Call.call(
               session,
               {:complete_tool_effect, request, checkpoint, call_id, message, conflicting, counts}
             )

    assert {:ok, ^draft} = ProjectView.read_file(view, "buffer.txt")
    assert [%{path: ^path, before: before, after: after_content}] = saved.file_changes

    assert :ok = stop_supervised({:session, context.suffix})

    reopened = start_session(%{context | suffix: {context.suffix, :reopened}})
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
               &match?({:tool_call, %{name: "write_file"}}, &1)
             )

    assert {:ok, ^draft} = ProjectView.read_file(view, "buffer.txt")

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

  test "a high-churn replacement saves a completed file change without guessed line counts",
       context do
    path = Path.join(context.project, "rewrite.txt")
    before = "original\n"
    replacement = Enum.map_join(1..258, &"new-#{&1}\n")
    File.write!(path, before)
    {:ok, view} = ProjectView.direct(context.project)

    session =
      start_session(context,
        provider_opts: [
          project_view: view,
          llm_client: seeded_writer_client("rewrite.txt", path, before)
        ]
      )

    assert :ok = Session.send_prompt(session, replacement)
    await_done(session, "write_file")
    assert File.read!(path) == replacement

    assert {:ok, %{messages: messages, file_changes: [%{path: ^path, identity: identity}]}} =
             SessionStore.load(Session.session_id(session), context.store_dir,
               artifact_runtime: context.runtime
             )

    assert {:tool_call,
            %ToolCall{
              status: :complete,
              source: %{identity: ^identity, path: ^path},
              diff_counts: nil
            }} = Enum.find(messages, &match?({:tool_call, %{name: "write_file"}}, &1))

    assert {:tool_call, %ToolCall{preview: %{kind: :target, lines: lines}}} =
             Enum.find(
               Session.messages(session),
               &match?({:tool_call, %{name: "write_file"}}, &1)
             )

    assert "Change is too large to preview." in lines
  end

  test "a no-op native write saves known zero counts without recording a file change", context do
    path = Path.join(context.project, "no-op.txt")
    File.write!(path, "same content\n")
    assert {:ok, view} = ProjectView.direct(context.project)

    session =
      start_session(context,
        provider_opts: [
          project_view: view,
          llm_client: seeded_writer_client("no-op.txt", path, "same content\n")
        ]
      )

    assert :ok = Session.send_prompt(session, "same content\n")
    await_done(session, "write_file")

    assert {:ok, %{messages: messages, file_changes: []}} =
             SessionStore.load(Session.session_id(session), context.store_dir,
               artifact_runtime: context.runtime
             )

    assert {:tool_call, %ToolCall{status: :complete, diff_counts: {0, 0}, source: nil}} =
             Enum.find(messages, &match?({:tool_call, %{name: "write_file"}}, &1))
  end

  test "a nonzero test job saves a failed tool step and its exact failure count", context do
    session =
      start_session(context,
        tool_calls: [{"shell", %{"command" => "mix test test/retry_test.exs"}, "failed-tests"}],
        provider_opts: [process_backend: ShellResultBackend],
        hold_transport: 2
      )

    assert :ok = Session.send_prompt(session, "Run the test")

    assert_receive {:agent_event, ^session,
                    {:tool_ended, %Event.ToolEnd{name: "shell", outcome: :error}}}

    assert_receive {:transport_held, 2, worker}

    assert {:ok, %{messages: messages}} =
             SessionStore.load(Session.session_id(session), context.store_dir,
               artifact_runtime: context.runtime
             )

    assert {:tool_call, %ToolCall{status: :error, failure_summary: "1 failure"} = failed} =
             Enum.find(messages, &match?({:tool_call, %{id: "failed-tests"}}, &1))

    assert ToolCall.reconcile(failed, :error, nil, failed.result, failed.output).failure_summary ==
             "1 failure"

    send(worker, :release_transport)
    await_idle(session)
  end

  test "Talk saves the observed exit and capture loss independently", context do
    commands = [
      {"byte-cutoff", "exit 0", {:completed, 0}, :complete,
       {:capture_byte_limit, "byte limit reached"}, "retained command output"},
      {"partial", "printf partial; exit 0", {:completed, 0}, :complete,
       {:session_disk_quota, "session disk quota"}, "retained command output"},
      {"no-reference", "printf preview; exit 0", {:completed, 0}, :complete,
       {:disk_full, "disk full"}, "command preview"},
      {"nonzero", "printf preview; exit 7", {:failed, 7}, :error, {:disk_full, "disk full"},
       "command preview"},
      {"unobserved", "printf unobserved", {:failed, nil}, :error, {:disk_full, nil},
       "interrupted command output"}
    ]

    tool_calls =
      for {id, command, _verdict, _outcome, _capture, _text} <- commands do
        {"shell", %{"command" => command}, id}
      end

    session =
      start_session(context,
        tool_calls: tool_calls,
        provider_opts: [process_backend: ShellResultBackend],
        hold_transport: 2
      )

    assert :ok = Session.send_prompt(session, "Run these commands")

    results =
      for {id, _command, {verdict, code}, outcome, {reason, notice}, text} <- commands do
        is_error = outcome == :error

        assert_receive {:agent_event, ^session,
                        {:tool_ended,
                         %Event.ToolEnd{
                           tool_call_id: ^id,
                           outcome: ^outcome,
                           is_error: ^is_error,
                           result: result,
                           output: %Output{
                             capture: {:incomplete, ^reason},
                             job_verdict: {^verdict, ^code}
                           }
                         }}}

        assert result =~ text

        if is_integer(code) do
          assert result =~ "exited with status #{code}"
          assert result =~ "Output capture is incomplete: #{notice}."
        end

        {id, outcome, is_error, reason, result}
      end

    assert_receive {:transport_held, 2, worker}

    assert {:ok, %{messages: messages}} =
             SessionStore.load(Session.session_id(session), context.store_dir,
               artifact_runtime: context.runtime
             )

    for {id, outcome, is_error, reason, result} <- results do
      assert {:tool_call,
              %ToolCall{
                status: ^outcome,
                is_error: ^is_error,
                result: ^result,
                output: %Output{capture: {:incomplete, ^reason}}
              }} = Enum.find(messages, &match?({:tool_call, %{id: ^id}}, &1))
    end

    send(worker, :release_transport)
    await_idle(session)
  end

  test "reused native call IDs retain their own committed source and transcript revision",
       context do
    first = Path.join(context.project, "first.txt")
    second = Path.join(context.project, "second.txt")
    File.write!(first, "original\n")
    File.write!(second, "original\n")
    {:ok, first} = Minga.Project.Root.canonical_path(first)
    {:ok, second} = Minga.Project.Root.canonical_path(second)
    {:ok, view} = ProjectView.direct(context.project)

    assert {:ok, _} =
             Options.set(context.options_name, :agent_tool_permissions, %{"write_file" => :ask})

    client = fn model, messages, options ->
      with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, options) do
        reversed = Enum.reverse(messages)
        user = Enum.find(reversed, &(&1.role == :user))
        prompt = Enum.map_join(user.content, "", & &1.text)

        {name, path} =
          if prompt == "first\n", do: {"first.txt", first}, else: {"second.txt", second}

        revision = FileMutation.revision("original\n", nil, {:project_view, path})
        stream_response(model, seeded_writer_chunks(reversed, name, revision, "reused"))
      end
    end

    session = start_session(context, provider_opts: [project_view: view, llm_client: client])

    sources =
      for {prompt, path} <- [{"first\n", first}, {"second\n", second}] do
        assert :ok = Session.send_prompt(session, prompt)

        assert_receive {:agent_event, ^session,
                        {:tool_started,
                         %Event.ToolStart{
                           name: "write_file",
                           tool_call_id: "reused",
                           invocation_key: {request, checkpoint, "reused"} = key
                         }}}

        assert is_binary(request) and is_binary(checkpoint)

        assert_receive {:agent_event, ^session, {:approval_pending, %Public{target: approval}}}

        assert {:snapshot, snapshot} = Session.transcript_since(session, :snapshot)

        entry =
          Enum.find(snapshot.entries, fn
            %{message: {:tool_call, %ToolCall{invocation_key: ^key}}} -> true
            _ -> false
          end)

        assert %{id: entry_id, message: {:tool_call, %ToolCall{status: :running, source: nil}}} =
                 entry

        assert :ok = Session.respond_to_approval(session, approval, :approve)

        assert_receive {:agent_event, ^session,
                        {:tool_ended,
                         %Event.ToolEnd{
                           name: "write_file",
                           outcome: :complete,
                           result: result,
                           output: output
                         }}}

        await_idle(session)
        source = %{identity: key, path: path}

        assert {:changes, changes} = Session.transcript_since(session, snapshot.cursor)

        assert %{
                 message:
                   {:tool_call, %ToolCall{source: ^source, result: ^result, output: ^output}}
               } =
                 Enum.find(changes.entries, &(&1.id == entry_id))

        assert File.read!(path) == prompt
        source
      end

    [first_source, second_source] = sources
    refute first_source.identity == second_source.identity

    assert {:ok, saved} =
             SessionStore.load(Session.session_id(session), context.store_dir,
               artifact_runtime: context.runtime
             )

    saved_sources =
      for {:tool_call, %ToolCall{name: "write_file", source: source}} <- saved.messages,
          do: source

    assert saved_sources == sources

    assert MapSet.new(Enum.map(saved.file_changes, &{&1.identity, &1.path})) ==
             MapSet.new(Enum.map(sources, &{&1.identity, &1.path}))
  end

  defp seeded_writer_client(name, path, initial) do
    revision = FileMutation.revision(initial, nil, {:project_view, path})

    fn model, messages, options ->
      with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, options) do
        stream_response(
          model,
          seeded_writer_chunks(Enum.reverse(messages), name, revision, "write")
        )
      end
    end
  end

  defp seeded_writer_chunks([%{role: :user, content: parts} | _], name, revision, id) do
    [
      StreamChunk.tool_call(
        "write_file",
        %{
          "path" => name,
          "mode" => "replace",
          "content" => Enum.map_join(parts, "", & &1.text),
          "expected_revision" => revision
        },
        %{id: id}
      ),
      StreamChunk.meta(%{finish_reason: :tool_use})
    ]
  end

  defp seeded_writer_chunks(_messages, _name, _revision, _id), do: [StreamChunk.text("finished")]

  defp file_writer_client(path) do
    fn model, messages, options ->
      with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, options),
           do: stream_response(model, file_writer_chunks(path, Enum.reverse(messages), nil))
    end
  end

  defp file_writer_chunks(path, [%{role: :user} | _], _write_id) do
    [
      StreamChunk.tool_call("read_file", %{"path" => path}, %{
        id: "read-" <> Integer.to_string(System.unique_integer([:positive]))
      }),
      StreamChunk.meta(%{finish_reason: :tool_use})
    ]
  end

  defp file_writer_chunks(
         path,
         [%{role: :tool, name: "read_file", content: parts} | _] = messages,
         write_id
       ) do
    result = Enum.map_join(parts, "", & &1.text)

    case Regex.run(~r/\[expected_revision: ([0-9a-f]{64})\]\z/, result) do
      [_, revision] ->
        user = Enum.find(messages, &(&1.role == :user))
        content = Enum.map_join(user.content, "", & &1.text)

        [
          StreamChunk.tool_call(
            "write_file",
            %{
              "path" => path,
              "mode" => "replace",
              "content" => content,
              "expected_revision" => revision
            },
            %{id: write_id || "write-" <> Integer.to_string(System.unique_integer([:positive]))}
          ),
          StreamChunk.meta(%{finish_reason: :tool_use})
        ]

      nil ->
        [StreamChunk.text("read failed; no mutation attempted")]
    end
  end

  defp file_writer_chunks(_path, _messages, _write_id), do: [StreamChunk.text("finished")]

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
