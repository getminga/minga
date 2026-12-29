defmodule MingaAgent.EventLog.SessionIntegrationTest do
  use ExUnit.Case, async: true

  alias Minga.Test.Call
  alias MingaAgent.Event
  alias MingaAgent.EventLog
  alias MingaAgent.EventLog.ControllableStore
  alias MingaAgent.EventLog.Failure
  alias MingaAgent.EventLog.Store
  alias MingaAgent.Session
  alias MingaAgent.TodoItem

  setup do: %{tmp_dir: Minga.Test.TempDir.create!()}

  # The replay fixture commits several durable checkpoints before reporting completion.
  @durable_workflow_timeout 30_000

  defmodule SteeringProvider do
    @behaviour MingaAgent.Provider

    use GenServer
    alias Minga.Test.ProviderRequest

    @impl MingaAgent.Provider
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl MingaAgent.Provider
    def send_prompt(pid, request), do: Call.call(pid, {:prompt, request})

    @impl MingaAgent.Provider
    def abort(pid, _request_id), do: GenServer.cast(pid, :abort)

    @impl MingaAgent.Provider
    def new_session(pid), do: GenServer.cast(pid, :new_session)

    @impl MingaAgent.Provider
    def get_state(_pid), do: {:ok, %{model: "test", is_streaming: true, token_usage: nil}}

    @impl true
    def init(opts) do
      {:ok,
       %{
         subscriber: Keyword.fetch!(opts, :subscriber),
         prompt_observer: Keyword.get(opts, :prompt_observer)
       }}
    end

    @impl true
    def handle_call({:prompt, request}, _from, state) do
      text = ProviderRequest.text(request)
      ProviderRequest.emit(state.subscriber, request, %Event.AgentStart{})
      ProviderRequest.emit(state.subscriber, request, %Event.TextDelta{delta: text})
      notify_prompt_observer(state.prompt_observer, text, request)
      {:reply, :ok, state}
    end

    @impl true
    def handle_cast(:abort, state), do: {:noreply, state}
    def handle_cast(:new_session, state), do: {:noreply, state}

    defp notify_prompt_observer(nil, _text, _request), do: :ok

    defp notify_prompt_observer(pid, text, request),
      do: send(pid, {:steering_provider_prompt, text, request})
  end

  defmodule ReplayProvider do
    @behaviour MingaAgent.Provider

    use GenServer
    alias Minga.Test.ProviderRequest

    @impl MingaAgent.Provider
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl MingaAgent.Provider
    def send_prompt(pid, request), do: GenServer.cast(pid, {:prompt, request})

    @impl MingaAgent.Provider
    def abort(pid, _request_id), do: GenServer.cast(pid, :abort)

    @impl MingaAgent.Provider
    def new_session(pid), do: GenServer.cast(pid, :new_session)

    @impl MingaAgent.Provider
    def get_state(_pid), do: {:ok, %{model: "test", is_streaming: false, token_usage: nil}}

    @impl true
    def init(opts) do
      {:ok,
       %{
         subscriber: Keyword.fetch!(opts, :subscriber),
         test_pid: Keyword.get(opts, :test_pid)
       }}
    end

    @impl true
    def handle_cast({:prompt, request}, state) do
      text = ProviderRequest.text(request)
      ProviderRequest.emit(state.subscriber, request, %Event.AgentStart{})
      ProviderRequest.emit(state.subscriber, request, %Event.TextDelta{delta: text})

      args = %{path: "secret.txt", api_key: "nope"}

      assistant_tool_message = %ReqLLM.Message{
        role: :assistant,
        content: [ReqLLM.Message.ContentPart.text(text)],
        tool_calls: [ReqLLM.ToolCall.new("tool-1", "read_file", JSON.encode!(args))]
      }

      calls = [
        %{tool_call_id: "tool-1", name: "read_file", arguments: args}
      ]

      :ok = Minga.Test.SessionCase.admit_stub_dispatch!(state.subscriber, request.request_id)

      {:ok, checkpoint_id} =
        Call.call(
          state.subscriber,
          {:checkpoint_tool_group, request.request_id,
           Enum.concat(request.messages, [assistant_tool_message]), calls}
        )

      {:ok, _artifact_store} =
        Call.call(
          state.subscriber,
          {:admit_tool_effect, request.request_id, checkpoint_id, "tool-1", "read_file", args}
        )

      ProviderRequest.emit(state.subscriber, request, %Event.AgentStart{})

      ProviderRequest.emit(
        state.subscriber,
        request,
        %Event.ToolStart{tool_call_id: "tool-1", name: "read_file", args: args}
      )

      result_message =
        ReqLLM.Context.tool_result_message("read_file", "tool-1", "ok", %{
          is_error: false,
          tool_outcome: :complete
        })

      :ok =
        Call.call(
          state.subscriber,
          {:complete_tool_effect, request.request_id, checkpoint_id, "tool-1", result_message,
           nil, nil}
        )

      ProviderRequest.emit(
        state.subscriber,
        request,
        %Event.ToolEnd{
          tool_call_id: "tool-1",
          name: "read_file",
          outcome: :complete,
          result: "ok",
          is_error: false
        }
      )

      outcome =
        MingaAgent.Session.Outcome.new(
          request,
          request.messages ++
            [assistant_tool_message, result_message, ReqLLM.Context.assistant(text)]
        )

      ProviderRequest.emit(
        state.subscriber,
        request,
        %Event.AgentEnd{usage: nil, outcome: outcome}
      )

      notify_completion(state.test_pid, state.subscriber, text)

      {:noreply, state}
    end

    def handle_cast(:abort, state), do: {:noreply, state}
    def handle_cast(:new_session, state), do: {:noreply, state}

    defp notify_completion(test_pid, subscriber, text) when is_pid(test_pid) do
      MingaAgent.Session.status(subscriber)
      send(test_pid, {:replay_provider_finished, text})
    end

    defp notify_completion(nil, _subscriber, _text), do: :ok
  end

  defmodule TodoProvider do
    @behaviour MingaAgent.Provider

    use GenServer
    alias Minga.Test.ProviderRequest

    @impl MingaAgent.Provider
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl MingaAgent.Provider
    def send_prompt(pid, request), do: GenServer.cast(pid, {:prompt, request})

    @impl MingaAgent.Provider
    def abort(pid, _request_id), do: GenServer.cast(pid, :abort)

    @impl MingaAgent.Provider
    def new_session(pid), do: GenServer.cast(pid, :new_session)

    @impl MingaAgent.Provider
    def get_state(_pid), do: {:ok, %{model: "test", is_streaming: false, token_usage: nil}}

    @impl true
    def init(opts) do
      {:ok,
       %{subscriber: Keyword.fetch!(opts, :subscriber), test_pid: Keyword.fetch!(opts, :test_pid)}}
    end

    @impl true
    def handle_cast({:prompt, request}, state) do
      text = ProviderRequest.text(request)
      ProviderRequest.emit(state.subscriber, request, %Event.AgentStart{})
      ProviderRequest.emit(state.subscriber, request, %Event.TextDelta{delta: text})

      ProviderRequest.emit(
        state.subscriber,
        request,
        %Event.TodoPlan{
          todos: [
            %TodoItem{id: "1", description: "Inspect files", status: :in_progress}
          ]
        }
      )

      ProviderRequest.complete(state.subscriber, request, text)
      MingaAgent.Session.status(state.subscriber)
      send(state.test_pid, :todo_provider_finished)
      {:noreply, state}
    end

    def handle_cast(:abort, state), do: {:noreply, state}
    def handle_cast(:new_session, state), do: {:noreply, state}
  end

  test "session broadcasts are durably recorded for replay", %{tmp_dir: tmp_dir} do
    log_name = unique_name("session-log")

    log_pid =
      start_supervised!(
        {EventLog, name: log_name, db_dir: tmp_dir, retention_sweep?: false, health_check: :none}
      )

    suffix = System.unique_integer([:positive])

    artifact_opts = [
      name: nil,
      root: Path.join(tmp_dir, "artifacts"),
      quota: Module.concat(__MODULE__, "ReplayArtifactQuota#{suffix}"),
      registry: Module.concat(__MODULE__, "ReplayArtifactRegistry#{suffix}"),
      store_supervisor: Module.concat(__MODULE__, "ReplayArtifactStores#{suffix}")
    ]

    start_supervised!({MingaAgent.ArtifactSupervisor, artifact_opts})
    {:ok, artifact_runtime} = MingaAgent.ArtifactSupervisor.runtime(artifact_opts)

    session =
      start_supervised!(
        {Session,
         session_id: "stable-session",
         provider: ReplayProvider,
         event_log_server: log_name,
         persist?: true,
         session_store_dir: tmp_dir,
         hooks_enabled?: false,
         artifact_runtime: artifact_runtime,
         provider_opts: [test_pid: self()]}
      )

    Call.state(session)
    assert :ok = Session.send_prompt(session, "hello")
    assert_receive {:replay_provider_finished, "hello"}, @durable_workflow_timeout

    # The provider has drained the Session's events; now wait for their commits.
    db = open_read_connection!(tmp_dir, log_pid)
    assert {:ok, events} = EventLog.events_after(db, "stable-session", 0, 50)
    event_types = Enum.map(events, & &1.event_type)

    assert :session_started in event_types
    assert :user_message in event_types
    assert :assistant_delta in event_types
    assert :tool_call_started in event_types
    assert :tool_call_finished in event_types
    assert :waiting_for_input in event_types

    user_message = Enum.find(events, &(&1.event_type == :user_message))
    assert user_message.payload["text"] == "hello"

    tool_start = Enum.find(events, &(&1.event_type == :tool_call_started))
    assert tool_start.payload["tool_call_id"] == "tool-1"
    assert tool_start.payload["args"]["api_key"] == "[REDACTED]"

    tool_end = Enum.find(events, &(&1.event_type == :tool_call_finished))
    assert tool_end.payload["tool_call_id"] == "tool-1"
    :ok = Store.close(db)
  end

  test "an unsolicited current-provider plan cannot replace or publish the Session checklist",
       %{tmp_dir: tmp_dir} do
    log_name = unique_name("todo-log")

    log_pid =
      start_supervised!(
        {EventLog, name: log_name, db_dir: tmp_dir, retention_sweep?: false, health_check: :none}
      )

    session =
      start_supervised!(
        {Session,
         session_id: "todo-session",
         provider: TodoProvider,
         provider_opts: [test_pid: self()],
         event_log_server: log_name,
         persist?: false,
         hooks_enabled?: false}
      )

    assert :ok = Session.subscribe(session)
    assert :ok = Session.send_prompt(session, "plan this")
    assert_receive :todo_provider_finished

    refute_received {:agent_event, ^session, {:todo_plan_updated, _}}
    assert {0, []} = MingaAgent.Checklist.snapshot(Session.editor_snapshot(session).checklist)

    # The provider's status call returned after the Session handled AgentEnd and recorded the idle turn end.
    db = open_read_connection!(tmp_dir, log_pid)
    assert {:ok, events} = EventLog.events_after(db, "todo-session", 0, 50)
    assert Enum.any?(events, &(&1.event_type == :waiting_for_input))
    refute Enum.any?(events, &(&1.event_type == :todo_plan_updated))
    :ok = Store.close(db)
  end

  test "event log recursively redacts secrets and process identifiers", %{tmp_dir: tmp_dir} do
    log_name = unique_name("redaction-log")

    log_pid =
      start_supervised!(
        {EventLog, name: log_name, db_dir: tmp_dir, retention_sweep?: false, health_check: :none}
      )

    assert {:queued, receipt} =
             EventLog.record(
               "redaction-session",
               :system_message,
               %{
                 remote_token: "remote-secret",
                 nested: %{
                   access_token: "access-secret",
                   refresh_token: "refresh-secret",
                   authorization: "Bearer secret",
                   owner_pid: self(),
                   owner_ref: make_ref()
                 }
               },
               log_name
             )

    assert {:persisted, _event_id} = EventLog.await(receipt)
    assert :ok = EventLog.await_idle(log_pid)

    db = open_read_connection!(tmp_dir, log_pid)
    {:ok, [event]} = EventLog.events_after(db, "redaction-session", 0, 10)
    :ok = Store.close(db)

    assert event.payload["remote_token"] == "[REDACTED]"
    assert event.payload["nested"]["access_token"] == "[REDACTED]"
    assert event.payload["nested"]["refresh_token"] == "[REDACTED]"
    assert event.payload["nested"]["authorization"] == "[REDACTED]"
    assert event.payload["nested"]["owner_pid"] == "[PID]"
    assert event.payload["nested"]["owner_ref"] == "[REFERENCE]"
  end

  test "session stays responsive to a stalled critical write and exposes commitment failure" do
    log_name = unique_name("session-failure-log")

    start_supervised!(
      {EventLog,
       name: log_name,
       store_backend: ControllableStore,
       store_backend_opts: [controller: self()],
       writer_restart_delay_ms: 60_000,
       retention_sweep?: false,
       health_check: :none}
    )

    assert_receive {:event_log_store_open, writer, _path}
    send(writer, {:event_log_store_open_result, :ok})

    session =
      start_supervised!(
        {Session,
         session_id: "failure-session",
         provider: ReplayProvider,
         event_log_server: log_name,
         persist?: false,
         hooks_enabled?: false}
      )

    assert :ok = Session.subscribe(session, self(), role: :viewer)
    assert_receive {:agent_event, ^session, {:credentials_status, _configured?}}
    assert_receive {:event_log_store_insert, ^writer, %{event_type: :session_started}}
    assert Session.status(session) == :idle

    send(writer, {:event_log_store_insert_result, {:error, :disk_full}})

    assert_receive {:agent_event, ^session,
                    %Failure{
                      stage: :persistence,
                      receipt: receipt,
                      event_type: :session_started,
                      reason: :disk_full
                    }}

    assert is_reference(receipt)

    Session.add_system_message(session, "persistence recovered", :info)
    Call.state(session)
    assert_receive {:event_log_store_insert, ^writer, %{event_type: :system_message}}
    send(writer, {:event_log_store_insert_result, {:ok, 41}})
    assert :ok = EventLog.await_idle(log_name)
    Call.state(session)

    parent = self()

    late_subscriber =
      start_supervised!(
        {Task,
         fn ->
           forward = fn forward ->
             receive do
               {:agent_event, ^session, %Failure{}} = event ->
                 send(parent, {:late_subscriber, event})

               {:agent_event, ^session, _payload} = event ->
                 send(parent, {:late_subscriber, event})
                 forward.(forward)
             end
           end

           forward.(forward)
         end}
      )

    assert :ok = Session.subscribe(session, late_subscriber, role: :viewer)

    assert_receive {:late_subscriber,
                    {:agent_event, ^session, {:credentials_status, _configured?}}}

    assert_receive {:late_subscriber,
                    {:agent_event, ^session,
                     %Failure{
                       stage: :persistence,
                       receipt: nil,
                       event_type: :session_started,
                       reason: :disk_full
                     }}}

    refute_receive {:event_log_store_insert, ^writer, %{event_type: :error}}
  end

  test "subscriber disconnects are durably recorded", %{tmp_dir: tmp_dir} do
    log_name = unique_name("disconnect-log")

    log_pid =
      start_supervised!(
        {EventLog, name: log_name, db_dir: tmp_dir, retention_sweep?: false, health_check: :none}
      )

    session =
      start_supervised!(
        {Session,
         session_id: "disconnect-session",
         provider: ReplayProvider,
         event_log_server: log_name,
         persist?: false,
         hooks_enabled?: false,
         idle_gc_timeout_ms: 0}
      )

    client =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    on_exit(fn -> Process.exit(client, :kill) end)

    assert :ok = Session.subscribe(session, client, role: :driver)

    # Unsubscribe admits user_disconnected before it replies; the read connection awaits the commit.
    assert :ok = Session.unsubscribe(session, client)

    db = open_read_connection!(tmp_dir, log_pid)
    assert {:ok, events} = EventLog.events_after(db, "disconnect-session", 0, 50)
    disconnected = Enum.find(events, &(&1.event_type == :user_disconnected))

    assert disconnected.payload["role"] == "driver"
    assert disconnected.payload["reason"] == ":detached"
    assert Session.status(session) == :idle
    :ok = Store.close(db)
  end

  test "steering carried into a follow-up turn is recorded with content", %{tmp_dir: tmp_dir} do
    log_name = unique_name("steering-log")

    log_pid =
      start_supervised!(
        {EventLog, name: log_name, db_dir: tmp_dir, retention_sweep?: false, health_check: :none}
      )

    session =
      start_supervised!(
        {Session,
         session_id: "steering-session",
         provider: SteeringProvider,
         event_log_server: log_name,
         persist?: false,
         hooks_enabled?: false,
         provider_opts: [prompt_observer: self()]}
      )

    assert :ok = Session.subscribe(session)
    assert :ok = Session.send_prompt(session, "first")
    assert_receive {:steering_provider_prompt, "first", request}
    assert_receive {:agent_event, ^session, {:status_changed, :thinking}}
    assert {:queued, :steering} = Session.send_prompt(session, "while busy")
    Minga.Test.ProviderRequest.complete(session, request, "first response")
    assert_receive {:steering_provider_prompt, "while busy", _request}
    # The Session admits each user_message before it hands that prompt to the provider.
    db = open_read_connection!(tmp_dir, log_pid)
    assert {:ok, events} = EventLog.events_after(db, "steering-session", 0, 50)

    user_texts =
      events |> Enum.filter(&(&1.event_type == :user_message)) |> Enum.map(& &1.payload["text"])

    assert "first" in user_texts
    assert "while busy" in user_texts
    :ok = Store.close(db)
  end

  test "history remains queryable after the session process dies", %{tmp_dir: tmp_dir} do
    log_name = unique_name("crash-log")

    log_pid =
      start_supervised!(
        {EventLog, name: log_name, db_dir: tmp_dir, retention_sweep?: false, health_check: :none}
      )

    session =
      start_supervised!(
        {Session,
         session_id: "crash-session",
         provider: ReplayProvider,
         event_log_server: log_name,
         persist?: false,
         hooks_enabled?: false}
      )

    Call.state(session)
    Session.add_system_message(session, "before crash", :info)
    Call.state(session)
    assert :ok = EventLog.await_idle(log_pid)

    ref = Process.monitor(session)
    Process.exit(session, :kill)
    assert_receive {:DOWN, ^ref, :process, ^session, :killed}

    db = open_read_connection!(tmp_dir, log_pid)
    assert {:ok, events} = EventLog.events_after(db, "crash-session", 0, 50)
    assert Enum.any?(events, &(&1.event_type == :session_started))
    :ok = Store.close(db)
  end

  test "recording a user message with image attachments persists cleanly without event log failure",
       %{tmp_dir: tmp_dir} do
    alias MingaAgent.DraftImages
    alias MingaAgent.DraftSnapshot
    alias MingaAgent.SessionStore
    alias MingaAgent.Tool.Output.Reference

    log_name = unique_name("image-user-msg-log")
    store_dir = Path.join(tmp_dir, "sessions")
    File.mkdir_p!(store_dir)

    log_pid =
      start_supervised!(
        {EventLog, name: log_name, db_dir: tmp_dir, retention_sweep?: false, health_check: :none}
      )

    session_id = "image-event-log-#{System.unique_integer([:positive])}"
    png = <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, "event-log-image-bytes">>

    session =
      start_supervised!(
        {Session,
         session_id: session_id,
         session_store_dir: store_dir,
         provider: SteeringProvider,
         event_log_server: log_name,
         hooks_enabled?: false,
         provider_opts: [prompt_observer: self()]}
      )

    assert :ok = Session.subscribe(session)

    # Enable image support on the test provider so Session resolves and sends the image part.
    Call.replace_state(session, fn state ->
      %{state | provider: %{state.provider | capabilities: [:streaming, :images]}}
    end)

    marker = DraftImages.marker(1)
    text = "Inspect " <> marker <> " closely"
    draft = %DraftSnapshot{text: text, cursor: {0, 0}, paste_blocks: [], attachments: []}

    assert {:ok, 1, {:images, [{1, image}]}} =
             SessionStore.attach_images(
               session_id,
               0,
               draft,
               [
                 %{
                   object_id: 1,
                   number: 1,
                   name: "diagram.png",
                   media_type: "image/png",
                   bytes: png
                 }
               ],
               store_dir,
               []
             )

    assert %Reference{} = image.reference
    assert :ok = Session.send_prompt(session, text)
    assert_receive {:steering_provider_prompt, _prompt_text, _request}

    db = open_read_connection!(tmp_dir, log_pid)
    assert {:ok, events} = EventLog.events_after(db, session_id, 0, 50)
    :ok = Store.close(db)

    assert Call.state(session).event_log_failure == nil
    refute_received {:agent_event, ^session, %Failure{}}

    user_event = Enum.find(events, &(&1.event_type == :user_message))
    assert user_event != nil
    assert user_event.payload["text"] == "Inspect [Image 1] closely"

    assert [att] = user_event.payload["attachments"]
    assert att["filename"] == "diagram.png"
    assert att["label"] == "[Image 1]"
    assert att["sha256"] == image.sha256
    assert att["media_type"] == "image/png"
    assert att["byte_size"] == byte_size(png)
    assert att["start_byte"] == 8
    assert att["end_byte"] == 17
    assert att["available?"] == true
    assert is_map(att["reference"])
    assert att["reference"]["sha256"] == image.reference.sha256
    assert att["reference"]["media_type"] == "image/png"
    assert att["reference"]["bytes"] == byte_size(png)
  end

  @spec open_read_connection!(String.t(), pid()) :: Store.db()
  defp open_read_connection!(tmp_dir, log_pid) do
    assert :ok = EventLog.await_idle(log_pid)
    assert {:ok, db} = EventLog.open_read_connection(db_dir: tmp_dir)
    db
  end

  @spec unique_name(String.t()) :: atom()
  defp unique_name(prefix) do
    String.to_atom("#{prefix}-#{System.unique_integer([:positive])}")
  end
end
