defmodule MingaEditor.Renderer.ServerTest do
  @moduledoc """
  Focused tests for the standalone Renderer GenServer.

  Pipeline details are covered in render-pipeline tests. This file checks the server-level contract: coalescing telemetry, crash tolerance, writeback, and async-vs-sync dispatch.
  """

  use ExUnit.Case, async: true

  alias Minga.Frontend.Adapter.GUI.Caches, as: GUICaches
  alias Minga.Core.Decorations
  alias Minga.RenderModel.Window.Row
  alias Minga.RenderModel.Window.LineIdentity
  alias Minga.RenderModel.Window.Gutter.Authorship
  alias Minga.Buffer.EditSource
  alias Minga.Test.Call
  alias Minga.Test.HandledObserver
  alias Minga.Test.HeadlessPort
  alias Minga.Diagnostics
  alias Minga.Diagnostics.Diagnostic
  alias Minga.LSP.SyncServer
  alias Minga.Project.FileTree
  alias MingaEditor.Frontend.ResourcePolicy
  alias MingaEditor.Frontend.Manager
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Layout
  alias MingaEditor.RenderPipeline
  alias MingaEditor.RenderPipeline.Content
  alias MingaEditor.RenderPipeline.FrameIntent
  alias MingaEditor.RenderPipeline.Input
  alias MingaEditor.RenderPipeline.Intent
  alias MingaEditor.RenderPipeline.WindowIntent
  alias MingaEditor.RenderPipeline.WorkspaceIntent
  alias MingaEditor.Shell.Entry
  alias MingaEditor.Shell.Registry.Snapshot
  alias MingaEditor.Shell.Runtime, as: ShellRuntime
  alias MingaEditor.Renderer.Caches
  alias MingaEditor.Renderer.AckLease
  alias MingaEditor.Renderer.FrameAttempt
  alias MingaEditor.Renderer.State, as: RendererState
  alias MingaEditor.Renderer.RenderReceipt
  alias MingaEditor.Renderer.Server, as: RendererServer
  alias MingaEditor.Renderer.Submission
  alias MingaEditor.Renderer.TextInteractionIndex.Reader
  alias MingaEditor.Renderer.TextPresentation
  alias MingaEditor.Mouse.TextEvent
  alias MingaEditor.Mouse.Target.Text, as: TextTarget
  alias MingaEditor.RenderModel.Window.SourceOffsetMap
  alias MingaEditor.RenderModel.Window.VisualRow
  alias MingaEditor.State.Render
  alias MingaEditor.State.RenderCorrelation
  alias MingaEditor.Renderer.RenderWindow, as: Window
  alias MingaEditor.State.Windows
  alias MingaEditor.UI.FontRegistry

  defmodule RecoveryForwarder do
    @moduledoc false

    use GenServer

    alias MingaEditor.Frontend.Manager
    alias MingaEditor.Renderer.Server, as: RendererServer
    alias MingaEditor.Renderer.Submission

    @spec start_link(keyword()) :: GenServer.on_start()
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl true
    @spec init(keyword()) :: {:ok, keyword()}
    def init(opts) do
      :ok = Manager.subscribe(Keyword.fetch!(opts, :manager))
      {:ok, opts}
    end

    @impl true
    def handle_info({:minga_input, {:ready, width, height, _text_inset, origin}}, opts) do
      if Agent.get(Keyword.fetch!(opts, :active), & &1) do
        :ok =
          RendererServer.cast_recovery(
            Keyword.fetch!(opts, :renderer),
            origin,
            Submission.full(Keyword.fetch!(opts, :intent)),
            Keyword.fetch!(opts, :frame_seq)
          )

        send(Keyword.fetch!(opts, :parent), {:replayed_ready, self(), width, height})
      end

      {:noreply, opts}
    end

    def handle_info({:minga_input, {:frame_applied, generation, frame_seq}} = message, opts) do
      RendererServer.frame_status(
        Keyword.fetch!(opts, :renderer),
        {:frame_applied, generation, frame_seq}
      )

      send(Keyword.fetch!(opts, :parent), {:forwarded, self(), message})
      {:noreply, opts}
    end

    def handle_info({:frame_port_admitted, generation, frame_seq}, opts) do
      RendererServer.frame_port_admitted(
        Keyword.fetch!(opts, :renderer),
        generation,
        frame_seq
      )

      {:noreply, opts}
    end

    def handle_info({:frame_write_expired, generation, frame_seq}, opts) do
      RendererServer.expire_unwritten_frame(
        Keyword.fetch!(opts, :renderer),
        generation,
        frame_seq
      )

      {:noreply, opts}
    end

    def handle_info(_message, opts), do: {:noreply, opts}
  end

  test "coalescing replaces older pending snapshots and emits telemetry" do
    renderer = start_renderer(self())
    attach_coalesce_handler(renderer)
    park_in_flight(renderer)

    RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 1)
    RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 2)
    RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 3)

    assert_receive {:tel, [:minga, :render, :coalesced], %{count: 1},
                    %{dropped_seq: 1, new_seq: 2}}

    assert_receive {:tel, [:minga, :render, :coalesced], %{count: 1},
                    %{dropped_seq: 2, new_seq: 3}}
  end

  test "acknowledged active presentation resolves directly while the renderer is blocked" do
    parent = self()
    presentation = text_presentation()

    pipeline = fn input ->
      case input.frame_seq do
        1 ->
          window =
            input.windows.map |> Map.fetch!(1) |> Window.put_text_presentation(presentation)

          send(parent, {:presentation_pipeline, input.frame_seq})

          %{
            input
            | windows: Windows.set_map(input.windows, %{1 => window}),
              frame_admission: :accepted
          }

        2 ->
          send(parent, {:renderer_blocked, self()})

          receive do
            :release_renderer -> %{input | frame_admission: :accepted}
          end
      end
    end

    renderer = start_ack_renderer(self(), pipeline: pipeline, ack_timeout_ms: 60_000)
    reader = RendererServer.text_interaction_reader(renderer)

    RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 1)
    assert_receive {:presentation_pipeline, 1}
    RendererServer.frame_status(renderer, {:frame_applied, 1, 1})
    assert_receive {:render_done, %RenderReceipt{frame_seq: 1}}

    assert :ok =
             RendererServer.text_presentation_state(
               renderer,
               1,
               presentation.presentation_id,
               :active
             )

    RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 2)
    assert_receive {:renderer_blocked, ^renderer}

    assert {:ok, %TextTarget{line: 4, byte: 1}} = Reader.resolve(reader, text_event(presentation))

    send(renderer, :release_renderer)
  end

  test "interaction reader is protected and isolated from restarted renderer generations" do
    opts = [
      name: nil,
      editor_pid: nil,
      require_ack?: false,
      recovery_reserver: recovery_reserver()
    ]

    {:ok, renderer} = RendererServer.start_link(opts)
    reader = RendererServer.text_interaction_reader(renderer)
    %Reader{table: table} = reader

    assert_raise ArgumentError, fn -> :ets.insert(table, {:unauthorized, true}) end

    GenServer.stop(renderer)
    assert {:error, :unavailable} = Reader.resolve(reader, text_event(text_presentation()))

    {:ok, replacement} = RendererServer.start_link(opts)
    replacement_reader = RendererServer.text_interaction_reader(replacement)
    %Reader{table: replacement_table} = replacement_reader
    refute replacement_table == table

    assert {:error, :inactive} =
             Reader.resolve(replacement_reader, text_event(text_presentation()))

    GenServer.stop(replacement)
  end

  test "pipeline crashes drop frames without killing the server" do
    renderer = start_renderer(self(), pipeline: fn _input -> raise "boom" end)

    RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 42)

    await_idle(renderer)
    assert Process.alive?(renderer)
  end

  test "pipeline failure cannot commit its locally allocated font registry" do
    parent = self()

    pipeline = fn input ->
      {_id, allocated, true} =
        FontRegistry.get_or_register(input.font_registry, "Failed Fallback")

      send(parent, {:failed_font_registry, allocated})
      raise "boom after font allocation"
    end

    renderer = start_renderer(self(), pipeline: pipeline)
    RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 43)

    assert_receive {:failed_font_registry, failed_registry}
    assert FontRegistry.lookup(failed_registry, "Failed Fallback") == 1

    await_idle(renderer)
    assert Call.state(renderer).font_registry == FontRegistry.new()
  end

  test "retryable rejection reuses font ids and restores registration order" do
    parent = self()

    pipeline = fn input ->
      send(
        parent,
        {:font_registry_probe, input.frame_seq,
         FontRegistry.pending_registrations(input.font_registry)}
      )

      input =
        case input.frame_seq do
          20 ->
            {_id, registry, true} =
              FontRegistry.get_or_register(input.font_registry, "First Fallback")

            {_id, registry, true} = FontRegistry.get_or_register(registry, "Second Fallback")
            Input.with_font_registry(input, FontRegistry.mark_registered(registry))

          _ ->
            input
        end

      %{input | frame_admission: :accepted}
    end

    renderer = start_ack_renderer(self(), pipeline: pipeline)
    RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 20)
    assert_receive {:font_registry_probe, 20, []}

    RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 21)
    reject_base_sequence_mismatch(renderer, 1, 20, 0)

    assert_receive {:font_registry_probe, 21, [{1, "First Fallback"}, {2, "Second Fallback"}]}

    registry = Call.state(renderer).font_registry
    assert FontRegistry.lookup(registry, "First Fallback") == 1
    assert FontRegistry.lookup(registry, "Second Fallback") == 2
  end

  test "synchronous stale-buffer retries stop at the configured bound" do
    attempts = start_supervised!({Agent, fn -> 0 end})

    pipeline = fn _input ->
      Agent.update(attempts, &(&1 + 1))
      raise MingaEditor.Renderer.StaleBufferError, buffer: self(), expected_version: 0
    end

    renderer = start_renderer(self(), pipeline: pipeline)

    assert {:error, %MingaEditor.Renderer.StaleBufferError{}} =
             RendererServer.render_sync(renderer, Submission.full(stub_intent()), 42)

    assert Agent.get(attempts, & &1) == 4
    await_idle(renderer)
  end

  test "stale search rejects atomically without retrying and advances to the latest intent" do
    parent = self()
    generation = Minga.Search.IndexGeneration.new(self(), 1, 0, 0)
    stale_intent = %{stub_intent() | revision: 1}
    latest_intent = %{stale_intent | revision: 2}

    pipeline = fn input ->
      send(parent, {:search_generation_attempt, input.frame_seq, input.intent.revision})

      case input.intent.revision do
        1 -> raise MingaEditor.Renderer.StaleSearchError, generation: generation
        2 -> input
      end
    end

    renderer = start_renderer(self(), pipeline: pipeline)
    before = Call.state(renderer)

    assert {:error, %MingaEditor.Renderer.StaleSearchError{}} =
             RendererServer.render_sync(renderer, Submission.full(stale_intent), 42)

    after_rejection = Call.state(renderer)
    assert after_rejection.caches == before.caches
    assert_receive {:search_generation_attempt, synchronous_seq, 1}
    refute_received {:search_generation_attempt, _, _}

    :ok = :sys.suspend(renderer)
    RendererServer.cast_snapshot(renderer, Submission.full(stale_intent), 10)
    RendererServer.cast_snapshot(renderer, Submission.full(latest_intent), 11)
    :ok = :sys.resume(renderer)

    assert_receive {:search_generation_attempt, stale_seq, 1}
    assert_receive {:search_generation_attempt, latest_seq, 2}
    assert synchronous_seq < stale_seq
    assert stale_seq < latest_seq

    assert_receive {:render_done, %RenderReceipt{frame_seq: ^latest_seq, intent_revision: 2}}
    refute RendererServer.rendering?(renderer)
    refute_received {:search_generation_attempt, _, _}
    refute_received {:render_done, %RenderReceipt{frame_seq: ^stale_seq}}
  end

  test "exhausted async stale retries advance to the latest pending intent" do
    parent = self()

    pipeline = fn input ->
      send(parent, {:stale_retry_attempt, input.frame_seq})

      case input.frame_seq do
        10 ->
          raise MingaEditor.Renderer.StaleBufferError, buffer: self(), expected_version: 0

        11 ->
          input
      end
    end

    renderer = start_renderer(self(), pipeline: pipeline)
    :ok = :sys.suspend(renderer)
    RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 10)
    RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 11)
    :ok = :sys.resume(renderer)

    for _attempt <- 1..4 do
      assert_receive {:stale_retry_attempt, 10}
    end

    assert_receive {:stale_retry_attempt, 11}
    assert_receive {:render_done, %RenderReceipt{frame_seq: 11}}
    await_idle(renderer)
  end

  test "successful async render sends writeback and emits a frame" do
    renderer = start_renderer(self(), pipeline: &emit_commit_frame/1)
    state = build_editor_state(:tui, nil)
    snapshot = Input.from_editor_state(state)
    frame_ref = Minga.Test.HeadlessPort.prepare_await(state.frontend.port_manager)

    RendererServer.cast_snapshot(renderer, Submission.full(snapshot.intent), 123)

    assert {:ok, _screen} =
             Minga.Test.HeadlessPort.collect_frame(frame_ref)

    assert_receive {:render_done, %RenderReceipt{frame_seq: 123}}

    await_idle(renderer)
  end

  test "pending snapshots inherit the latest emitted caches before rendering" do
    parent = self()
    renderer = start_renderer(parent, pipeline: cache_probe_pipeline(parent))
    initial_caches = %Caches{last_emitted_frame_seq: 10}
    in_flight = stub_snapshot() |> Map.put(:caches, initial_caches) |> intent_of()
    pending = stub_snapshot() |> Map.put(:caches, initial_caches) |> intent_of()

    token = make_ref()

    Call.replace_state(renderer, fn state ->
      state
      |> RendererState.schedule_frame(FrameAttempt.new(in_flight, 11, 0), token)
      |> elem_from_coalesce(FrameAttempt.new(pending, 12, 0))
    end)

    send(renderer, {:do_render, token})

    assert_receive {:pipeline_input, 11, 0}
    assert_receive {:pipeline_input, 12, 11}

    assert_receive {:render_done, %RenderReceipt{frame_seq: 11}}

    assert_receive {:render_done, %RenderReceipt{frame_seq: 12}}
  end

  test "in-flight and pending structural edits rebase through renderer-owned lineage" do
    state = build_editor_state(:tui, nil, "a\nb\nc")
    snapshot = Input.from_editor_state(state)
    buffer = state.workspace.buffers.active
    renderer = start_ack_renderer(self(), pipeline: lineage_probe_pipeline(self()))

    RendererServer.cast_snapshot(renderer, Submission.full(snapshot.intent), 70)
    assert_receive {:lineage_probe, 70, nil, 0, [0, 1, 2], 0}

    :ok = Minga.Buffer.Process.move_to(buffer, {0, 0})
    :ok = Minga.Buffer.Process.insert_text(buffer, "new\n")
    RendererServer.cast_snapshot(renderer, Submission.full(snapshot.intent), 71)
    RendererServer.frame_status(renderer, {:frame_applied, 1, 70})

    assert_receive {:lineage_probe, 71, [3, 0, 1, 2], 1, [3, 0, 1, 2], 1}
  end

  test "rejection rehydrates lineage in a fresh content epoch" do
    state = build_editor_state(:tui, nil, "a\nb")
    snapshot = Input.from_editor_state(state)
    buffer = state.workspace.buffers.active
    renderer = start_ack_renderer(self(), pipeline: lineage_probe_pipeline(self()))

    RendererServer.cast_snapshot(renderer, Submission.full(snapshot.intent), 80)
    assert_receive {:lineage_probe, 80, nil, 0, [0, 1], 0}

    :ok = Minga.Buffer.Process.move_to(buffer, {0, 0})
    :ok = Minga.Buffer.Process.insert_text(buffer, "new\n")
    RendererServer.cast_snapshot(renderer, Submission.full(snapshot.intent), 81)
    reject_base_sequence_mismatch(renderer, 1, 80, 0)
    assert_receive {:lineage_probe, 81, nil, 0, [0, 1, 2], 1}
    RendererServer.frame_status(renderer, {:frame_applied, 2, 81})
  end

  test "pipeline failure keeps renderer-consumed lineage for pending replay" do
    state = build_editor_state(:tui, nil, "a\nb")
    snapshot = Input.from_editor_state(state)
    buffer = state.workspace.buffers.active
    failure_mode = start_supervised!({Agent, fn -> :succeed end})

    renderer =
      start_renderer(self(), pipeline: failing_lineage_probe_pipeline(self(), failure_mode))

    RendererServer.cast_snapshot(renderer, Submission.full(snapshot.intent), 89)
    assert_receive {:lineage_probe, 89, nil, 0, [0, 1], 0}
    assert_receive {:render_done, %RenderReceipt{frame_seq: 89}}

    :ok = Minga.Buffer.Process.move_to(buffer, {0, 0})
    :ok = Minga.Buffer.Process.insert_text(buffer, "new\n")
    Agent.update(failure_mode, fn _ -> :fail_once end)

    token = make_ref()

    Call.replace_state(renderer, fn renderer_state ->
      renderer_state
      |> RendererState.schedule_frame(FrameAttempt.new(snapshot.intent, 90, 0), token)
      |> elem_from_coalesce(FrameAttempt.new(snapshot.intent, 91, 0))
    end)

    send(renderer, {:do_render, token})

    assert_receive {:lineage_probe, 90, [2, 0, 1], 1, [2, 0, 1], 1}
    assert_receive {:lineage_probe, 91, [2, 0, 1], 1, [2, 0, 1], 1}
  end

  test "idle renderer uses its latest caches when the editor writeback is still stale" do
    parent = self()
    renderer = start_renderer(parent, pipeline: cache_probe_pipeline(parent))
    stale_editor_snapshot = %{stub_snapshot() | caches: %Caches{last_emitted_frame_seq: 10}}

    Call.replace_state(renderer, fn state ->
      %{state | caches: %Caches{last_emitted_frame_seq: 11}}
    end)

    RendererServer.cast_snapshot(renderer, Submission.full(stale_editor_snapshot.intent), 12)

    assert_receive {:pipeline_input, 12, 11}

    assert_receive {:render_done, %RenderReceipt{frame_seq: 12}}
  end

  test "renderer ignores reset cache payloads from Editor intents" do
    parent = self()
    renderer = start_renderer(parent, pipeline: cache_probe_pipeline(parent))

    reset_snapshot = %{
      stub_snapshot()
      | caches: %Caches{last_emitted_frame_seq: 0, recovery_generation: 2}
    }

    Call.replace_state(renderer, fn state ->
      %{state | caches: %Caches{last_emitted_frame_seq: 11}}
    end)

    RendererServer.cast_snapshot(renderer, Submission.full(reset_snapshot.intent), 12)

    assert_receive {:pipeline_input, 12, 11}

    assert_receive {:render_done, %RenderReceipt{frame_seq: 12}}
  end

  test "frame credit phase serializes scheduled, awaiting ack, successor, and idle" do
    renderer = start_ack_renderer(self())
    assert Call.state(renderer).frame_credit == :idle

    RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 10)
    assert_receive {:ack_pipeline, 10, 1, 0, true}

    assert {:awaiting_ack, lease10, nil} = Call.state(renderer).frame_credit
    assert lease10.attempt.seq == 10

    RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 11)
    RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 12)

    assert {:awaiting_ack, ^lease10, %FrameAttempt{seq: 12}} =
             Call.state(renderer).frame_credit

    refute_received {:ack_pipeline, 11, _, _, _}
    refute_received {:ack_pipeline, 12, _, _, _}

    RendererServer.frame_status(renderer, {:frame_applied, 1, 10})
    assert_receive {:render_done, %RenderReceipt{frame_seq: 10}}
    assert_receive {:ack_pipeline, 12, 1, 10, false}

    RendererServer.frame_status(renderer, {:frame_applied, 1, 12})
    assert_receive {:render_done, %RenderReceipt{frame_seq: 12}}

    assert Call.state(renderer).frame_credit == :idle
    refute RendererServer.rendering?(renderer)
  end

  describe "frame acknowledgement credit" do
    test "rest-for-one renderer replacement reserves beyond the surviving connection and acknowledges its first keyframe" do
      parent = self()
      manager_name = unique_process_name(:generation_manager)
      renderer_name = unique_process_name(:generation_renderer)
      requested_seq = 60
      active = start_supervised!({Agent, fn -> false end}, id: make_ref())

      opener = fn _spec, _opts ->
        endpoint = make_ref()
        send(parent, {:recovery_port, endpoint})
        endpoint
      end

      commander = fn _port, batch, [:nosuspend] ->
        case batch do
          <<0x63, _epoch::32>> ->
            true

          _ ->
            send(parent, {:wire_batch, batch})
            true
        end
      end

      manager_child =
        {Manager,
         name: manager_name,
         renderer_path: "/nonexistent",
         port_mode: :connected,
         conn_epoch: 1,
         port_opener: opener,
         port_commander: commander}

      renderer_child =
        {RendererServer,
         name: renderer_name,
         editor_pid: parent,
         frontend_manager: manager_name,
         pipeline: connected_ack_pipeline(manager_name),
         require_ack?: true,
         ack_timeout_ms: 60_000}

      forwarder_child = %{
        id: RecoveryForwarder,
        start:
          {RecoveryForwarder, :start_link,
           [
             [
               manager: manager_name,
               renderer: renderer_name,
               active: active,
               parent: parent,
               intent: stub_intent(),
               frame_seq: requested_seq
             ]
           ]}
      }

      start_supervised!(%{
        id: :renderer_generation,
        start:
          {Supervisor, :start_link,
           [[manager_child, renderer_child, forwarder_child], [strategy: :rest_for_one]]},
        type: :supervisor
      })

      assert_receive {:recovery_port, port}
      manager = Process.whereis(manager_name)
      send(manager, {port, {:data, ready_packet(80, 24, 1)}})
      assert Manager.ready?(manager_name)

      assert :accepted =
               Manager.send_render_commands(manager_name, connected_frame_commands(50, 0, 5))

      assert_receive {:wire_batch, _generation_five_batch}
      send(manager, {port, {:data, <<0x0A, 5::32, 50::32>>}})
      assert Manager.output_pressure(manager_name).last_applied_generation == 5

      first_renderer = Process.whereis(renderer_name)

      :ok =
        RendererServer.reset_connection(
          renderer_name,
          Submission.full(stub_intent()),
          requested_seq
        )

      assert_receive {:wire_batch, old_frame_batch}
      assert {old_frame_seq, 0, old_generation} = frame_header(old_frame_batch)
      assert old_frame_seq >= requested_seq
      assert old_generation > 5

      assert RendererServer.request_recovery(renderer_name, old_generation, 0) ==
               :recovery_started

      # Manager holds old_retry_batch while old_frame_batch is still in flight; settling
      # old_frame_batch immediately drains old_retry_batch without writing through flight.
      refute_receive {:wire_batch, _write_through}, 30
      send(manager, {port, {:data, <<0x0A, old_generation::32, old_frame_seq::32>>}})

      assert_receive {:wire_batch, old_retry_batch}
      assert {retry_seq, 0, retry_generation} = frame_header(old_retry_batch)
      assert retry_seq > old_frame_seq
      assert retry_generation > old_generation

      send(manager, {port, {:data, <<0x0A, retry_generation::32, retry_seq::32>>}})

      assert_receive {:render_done, %RenderReceipt{frame_seq: ^retry_seq, keyframe?: true}}

      assert RendererServer.acknowledgement_state(renderer_name) == {retry_generation, retry_seq}

      Agent.update(active, fn _ -> true end)
      first_ref = Process.monitor(first_renderer)
      Process.exit(first_renderer, :kill)

      assert_receive {:DOWN, ^first_ref, :process, ^first_renderer, :killed}

      assert_receive {:replayed_ready, replacement_forwarder, 80, 24}
      replacement_renderer = Process.whereis(renderer_name)
      assert replacement_renderer != first_renderer

      assert_receive {:wire_batch, recovery_batch}
      assert {recovery_frame_seq, 0, recovery_generation} = frame_header(recovery_batch)
      assert recovery_generation > retry_generation
      assert recovery_frame_seq > retry_seq

      send(manager, {port, {:data, <<0x0A, 5::32, 50::32>>}})
      refute_receive {:forwarded, ^replacement_forwarder, _message}, 30

      send(manager, {port, {:data, <<0x0A, recovery_generation::32, recovery_frame_seq::32>>}})

      assert_receive {:forwarded, ^replacement_forwarder,
                      {:minga_input, {:frame_applied, ^recovery_generation, ^recovery_frame_seq}}}

      assert_receive {:render_done,
                      %RenderReceipt{frame_seq: ^recovery_frame_seq, keyframe?: true}}

      refute_receive {:wire_batch, _timeout_catch_up}, 50

      assert RendererServer.acknowledgement_state(renderer_name) ==
               {recovery_generation, recovery_frame_seq}

      # Duplicate ready while already connected and ready is ignored (ManagerReceive).
      send(manager, {port, {:data, ready_packet(80, 24, 1)}})
      refute_receive {:replayed_ready, ^replacement_forwarder, _, _}, 50
      refute_receive {:wire_batch, _duplicate_ready_batch}, 50

      # Once recovery_frame_seq is applied (idle), stale request_recovery with pre-ack base returns :stale.
      assert RendererServer.request_recovery(renderer_name, recovery_generation, 0) == :stale

      :ok =
        RendererServer.reset_connection(
          renderer_name,
          Submission.full(stub_intent()),
          recovery_frame_seq + 1
        )

      assert_receive {:wire_batch, in_flight_batch}
      assert {in_flight_seq, 0, in_flight_generation} = frame_header(in_flight_batch)

      assert RendererServer.request_recovery(
               renderer_name,
               in_flight_generation,
               recovery_frame_seq
             ) ==
               :recovery_started

      refute_receive {:wire_batch, _concurrent_write_through}, 30
      send(manager, {port, {:data, <<0x0A, in_flight_generation::32, in_flight_seq::32>>}})

      assert_receive {:wire_batch, concurrent_recovery_batch}

      assert {concurrent_frame_seq, 0, concurrent_recovery_generation} =
               frame_header(concurrent_recovery_batch)

      assert concurrent_frame_seq > in_flight_seq
      assert concurrent_recovery_generation > in_flight_generation

      send(
        manager,
        {port, {:data, <<0x0A, concurrent_recovery_generation::32, concurrent_frame_seq::32>>}}
      )

      assert_receive {:render_done, %RenderReceipt{frame_seq: ^concurrent_frame_seq}}

      assert RendererServer.acknowledgement_state(renderer_name) ==
               {concurrent_recovery_generation, concurrent_frame_seq}
    end

    test "an explicit recovery reserver supplies the complete context without consulting a Manager" do
      counter = :atomics.new(1, [])
      :ok = :atomics.put(counter, 1, 6)
      reserver = fn -> {:atomics.add_get(counter, 1, 1), 100} end

      renderer =
        start_ack_renderer(self(),
          frontend_manager: {:global, {__MODULE__, make_ref()}},
          recovery_reserver: reserver
        )

      intent = %{stub_intent() | revision: 37}
      assert Call.state(renderer).next_frame_seq == 100

      assert {:ok, %RenderReceipt{frame_seq: 100, intent_revision: 37}} =
               RendererServer.render_sync(renderer, Submission.full(intent), 1)

      assert_receive {:ack_pipeline, 100, 7, 0, true}
      RendererServer.frame_status(renderer, {:frame_applied, 7, 100})
      assert_receive {:render_done, %RenderReceipt{frame_seq: 100}}

      assert {:ok, %RenderReceipt{frame_seq: 101, intent_revision: 37}} =
               RendererServer.reset_keyframe_sync(renderer, Submission.full(intent), 1)

      assert_receive {:ack_pipeline, 101, 8, 0, true}
      RendererServer.frame_status(renderer, {:frame_applied, 8, 101})
      assert_receive {:render_done, %RenderReceipt{frame_seq: 101}}
      assert Call.state(renderer).next_frame_seq == 102
      assert :atomics.get(counter, 1) == 8
    end

    test "an independent pipeline defaults to its own initial context without a Manager" do
      renderer =
        start_supervised!(
          {RendererServer,
           name: nil,
           editor_pid: self(),
           frontend_manager: {:global, {__MODULE__, make_ref()}},
           pipeline: acknowledgement_probe_pipeline(self())}
        )

      assert Call.state(renderer).next_frame_seq == 1

      assert {:ok, %RenderReceipt{frame_seq: 1}} =
               RendererServer.render_sync(renderer, Submission.full(stub_intent()), 0)

      assert_receive {:ack_pipeline, 1, 1, 0, true}
      assert Call.state(renderer).next_frame_seq == 2
      refute RendererServer.rendering?(renderer)
    end

    for operation <- [
          :cast_snapshot,
          :render_sync,
          :reset_keyframe,
          :reset_keyframe_sync,
          :reset_connection,
          :reset_sync
        ] do
      test "#{operation} reserves beyond an acknowledged recovery without renumbering intent revisions" do
        operation = unquote(operation)
        renderer = start_ack_renderer(self(), ack_timeout_ms: 60_000)

        assert {:ok, %RenderReceipt{frame_seq: 20}} =
                 RendererServer.render_sync(renderer, Submission.full(stub_intent()), 20)

        assert_receive {:ack_pipeline, 20, 1, 0, true}

        assert {:awaiting_ack, %AckLease{attempt: %FrameAttempt{seq: 20}}, nil} =
                 Call.state(renderer).frame_credit

        assert RendererServer.acknowledgement_state(renderer) == {1, 0}

        RendererServer.frame_status(
          renderer,
          {:frame_rejected, 1, 20, 0, :base_sequence_mismatch, :retryable_recovery}
        )

        assert_receive {:ack_pipeline, 21, 2, 0, true}
        RendererServer.frame_status(renderer, {:frame_applied, 2, 21})
        assert_receive {:render_done, %RenderReceipt{frame_seq: 21}}
        RendererServer.frame_status(renderer, {:frame_applied, 1, 20})
        send(renderer, {:frame_ack_timeout, 1, 20})
        assert Call.state(renderer).next_frame_seq == 22

        for {requested, wire, revision} <- [{21, 22, 37}, {20, 23, 38}] do
          intent = %{stub_intent() | revision: revision}

          result =
            apply(RendererServer, operation, [renderer, Submission.full(intent), requested])

          if operation in [:render_sync, :reset_keyframe_sync, :reset_sync] do
            assert {:ok, %RenderReceipt{frame_seq: ^wire, intent_revision: ^revision}} = result
          else
            assert result == :ok
          end

          assert_receive {:ack_pipeline, ^wire, generation, base, keyframe?}

          if operation in [:cast_snapshot, :render_sync] do
            assert generation == 2
            assert base == wire - 1
            refute keyframe?
          else
            assert base == 0
            assert keyframe?
          end

          RendererServer.frame_status(renderer, {:frame_applied, generation, wire})

          assert_receive {:render_done,
                          %RenderReceipt{frame_seq: ^wire, intent_revision: ^revision}}

          assert %{next_frame_seq: next, frame_credit: :idle} = Call.state(renderer)
          assert next == wire + 1
          refute_received {:ack_pipeline, _, _, _, _}
        end
      end
    end

    test "only a matching frame acknowledgement promotes every pending GUI window delta" do
      renderer =
        start_ack_renderer(self(), pipeline: pending_window_delta_probe_pipeline(self()))

      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 9)
      assert_receive {:pending_window_deltas, 9, [1, 2]}

      assert {:awaiting_ack, lease, nil} = Call.state(renderer).frame_credit
      assert lease.output.caches.adapter_gui_caches.pending_window_delta_ids == MapSet.new([1, 2])

      RendererServer.frame_status(renderer, {:frame_applied, 2, 9})
      RendererServer.frame_status(renderer, {:frame_applied, 1, 8})

      unmatched = Call.state(renderer)
      assert unmatched.caches.adapter_gui_caches.last_window_content_fps == %{}
      assert {:awaiting_ack, ^lease, nil} = unmatched.frame_credit

      RendererServer.frame_status(renderer, {:frame_applied, 1, 9})
      assert_receive {:render_done, %RenderReceipt{frame_seq: 9}}

      committed = Call.state(renderer).caches.adapter_gui_caches
      assert committed.last_window_content_fps == %{1 => 101, 2 => 202}
      assert committed.pending_window_delta_ids == MapSet.new()
    end

    test "apply advances the base while duplicate, out-of-order, stale, and wrong-generation statuses do not" do
      renderer = start_ack_renderer(self())

      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 10)
      assert_receive {:ack_pipeline, 10, 1, 0, true}

      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 11)
      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 12)

      RendererServer.frame_status(renderer, {:frame_applied, 2, 10})
      RendererServer.frame_status(renderer, {:frame_applied, 1, 9})
      reject_base_sequence_mismatch(renderer, 1, 10, 99)
      assert RendererServer.acknowledgement_state(renderer) == {1, 0}

      assert {:awaiting_ack, %AckLease{attempt: %FrameAttempt{seq: 10}}, %FrameAttempt{seq: 12}} =
               Call.state(renderer).frame_credit

      refute_received {:ack_pipeline, _, _, _, _}

      RendererServer.frame_status(renderer, {:frame_applied, 1, 10})

      assert_receive {:render_done, %RenderReceipt{frame_seq: 10, keyframe?: true}}

      assert_receive {:ack_pipeline, 12, 1, 10, false}
      assert RendererServer.acknowledgement_state(renderer) == {1, 10}

      RendererServer.frame_status(renderer, {:frame_applied, 1, 10})
      reject_base_sequence_mismatch(renderer, 0, 12, 10)
      assert RendererServer.acknowledgement_state(renderer) == {1, 10}
      refute_received {:render_done, %RenderReceipt{frame_seq: 12}}
    end

    test "acknowledgement timeout retries the latest pending frame as a fresh-generation keyframe" do
      renderer =
        start_ack_renderer(self(), pipeline: first_generation_pending_delta_pipeline(self()))

      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 10)
      assert_receive {:ack_pipeline, 10, 1, 0, true}
      assert pending_lease_window_ids(renderer) == MapSet.new([1, 2])
      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 11)

      send(renderer, {:frame_ack_timeout, 1, 10})

      assert_receive {:ack_pipeline, 11, 2, 0, true}
      assert pending_lease_window_ids(renderer) == MapSet.new()
      assert Call.state(renderer).caches.adapter_gui_caches.last_window_content_fps == %{}
      assert RendererServer.acknowledgement_state(renderer) == {2, 0}
      refute_received {:render_done, %RenderReceipt{frame_seq: 10}}
    end

    test "late acknowledgement from a timed-out generation cannot release current credit" do
      renderer = start_ack_renderer(self())

      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 20)
      assert_receive {:ack_pipeline, 20, 1, 0, true}
      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 21)
      send(renderer, {:frame_ack_timeout, 1, 20})
      assert_receive {:ack_pipeline, 21, 2, 0, true}

      RendererServer.frame_status(renderer, {:frame_applied, 1, 20})
      assert RendererServer.acknowledgement_state(renderer) == {2, 0}
      refute_received {:render_done, %RenderReceipt{frame_seq: 20}}

      RendererServer.frame_status(renderer, {:frame_applied, 2, 21})
      assert_receive {:render_done, %RenderReceipt{frame_seq: 21}}
      assert RendererServer.acknowledgement_state(renderer) == {2, 21}
    end

    test "normal acknowledgement makes its queued timeout message harmless" do
      renderer = start_ack_renderer(self())

      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 30)
      assert_receive {:ack_pipeline, 30, 1, 0, true}
      RendererServer.frame_status(renderer, {:frame_applied, 1, 30})
      assert_receive {:render_done, %RenderReceipt{frame_seq: 30}}

      send(renderer, {:frame_ack_timeout, 1, 30})
      refute RendererServer.rendering?(renderer)
      assert RendererServer.acknowledgement_state(renderer) == {1, 30}
      refute_received {:ack_pipeline, _, _, _, _}

      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 31)
      assert_receive {:ack_pipeline, 31, 1, 30, false}
    end

    test "retryable rejection renders only latest pending intent as a fresh-generation keyframe" do
      renderer =
        start_ack_renderer(self(), pipeline: first_generation_pending_delta_pipeline(self()))

      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 20)
      assert_receive {:ack_pipeline, 20, 1, 0, true}
      assert pending_lease_window_ids(renderer) == MapSet.new([1, 2])
      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 21)

      RendererServer.frame_status(
        renderer,
        {:frame_rejected, 1, 20, 0, :base_sequence_mismatch, :retryable_recovery}
      )

      assert_receive {:ack_pipeline, 21, 2, 0, true}
      assert pending_lease_window_ids(renderer) == MapSet.new()
      assert Call.state(renderer).caches.adapter_gui_caches.last_window_content_fps == %{}
      assert RendererServer.acknowledgement_state(renderer) == {2, 0}
      refute_received {:ack_pipeline, _, 3, _, _}
      refute_received {:render_done, %RenderReceipt{frame_seq: 20}}
      RendererServer.frame_status(renderer, {:frame_applied, 2, 21})
      assert_receive {:render_done, %RenderReceipt{frame_seq: 21}}
      assert Call.state(renderer).next_frame_seq == 22
      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 21)
      assert_receive {:ack_pipeline, 22, 2, 21, false}
    end

    test "decoded retryable transcript rejection reaches renderer recovery" do
      renderer = start_ack_renderer(self())

      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 20)
      assert_receive {:ack_pipeline, 20, 1, 0, true}
      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 21)

      assert {:ok, decoded} =
               MingaEditor.Frontend.Protocol.decode_event(<<0x0B, 1::32, 20::32, 0::32, 11, 1>>)

      assert decoded ==
               {:frame_rejected, 1, 20, 0, :transcript_desync, :retryable_recovery}

      state = build_editor_state(:tui, renderer)
      assert {:noreply, ^state} = MingaEditor.handle_info({:minga_input, decoded}, state)

      assert_receive {:ack_pipeline, 21, 2, 0, true}
      assert RendererServer.acknowledgement_state(renderer) == {2, 0}
      refute_received {:render_done, %RenderReceipt{frame_seq: 20}}
    end

    test "correlated decode rejection starts recovery before its acknowledgement timeout" do
      renderer = start_ack_renderer(self(), ack_timeout_ms: 60_000)

      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 20)
      assert_receive {:ack_pipeline, 20, 1, 0, true}
      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 21)

      RendererServer.frame_status(
        renderer,
        {:frame_rejected, 1, 20, 0, :decode_failure, :retryable_recovery}
      )

      assert_receive {:ack_pipeline, 21, 2, 0, true}
      send(renderer, {:frame_ack_timeout, 1, 20})
      Call.state(renderer)
      assert RendererServer.acknowledgement_state(renderer) == {2, 0}
      refute_received {:ack_pipeline, _, 3, _, _}
      refute_received {:render_done, %RenderReceipt{frame_seq: 20}}
    end

    test "terminal resource rejection drops an identical queued render and preserves last good" do
      renderer = start_ack_renderer(self())
      intent = %{stub_intent() | revision: 101}
      submission = Submission.full(intent)

      RendererServer.cast_snapshot(renderer, submission, 10)
      assert_receive {:ack_pipeline, 10, 1, 0, true}
      RendererServer.frame_status(renderer, {:frame_applied, 1, 10})
      assert_receive {:render_done, %RenderReceipt{frame_seq: 10}}

      RendererServer.cast_snapshot(renderer, submission, 11)
      assert_receive {:ack_pipeline, 11, 1, 10, false}
      RendererServer.cast_snapshot(renderer, submission, 12)

      RendererServer.frame_status(
        renderer,
        {:frame_rejected, 1, 12, 10, :resource_policy, :terminal_frontend_failure}
      )

      assert RendererServer.acknowledgement_state(renderer) == {1, 10}
      assert RendererServer.rendering?(renderer)
      assert RendererServer.terminal_failure(renderer) == nil

      terminal = {:frame_rejected, 1, 11, 10, :resource_policy, :terminal_frontend_failure}
      RendererServer.frame_status(renderer, terminal)

      refute RendererServer.rendering?(renderer)
      assert RendererServer.acknowledgement_state(renderer) == {1, 10}

      assert %{generation: 1, frame_seq: 11, last_good_frame_seq: 10, reason: :resource_policy} =
               RendererServer.terminal_failure(renderer)

      refute_received {:render_done, %RenderReceipt{frame_seq: 11}}

      RendererServer.frame_status(renderer, terminal)

      RendererServer.frame_status(
        renderer,
        {:frame_rejected, 0, 11, 10, :resource_policy, :terminal_frontend_failure}
      )

      assert RendererServer.acknowledgement_state(renderer) == {1, 10}
      refute RendererServer.rendering?(renderer)
      refute_received {:ack_pipeline, _, _, _, _}
    end

    test "revision and input echo changes do not reopen a terminal render" do
      renderer = start_ack_renderer(self(), pipeline: adaptation_probe_pipeline(self()))
      intent = %{stub_intent() | revision: 201}

      RendererServer.cast_snapshot(renderer, Submission.full(intent), 20)
      assert_receive {:adaptation_pipeline, 20, 1, 0, true, false}

      queued = %{intent | revision: 202}
      RendererServer.cast_snapshot(renderer, Submission.full(queued), 21)

      RendererServer.frame_status(
        renderer,
        {:frame_rejected, 1, 20, 0, :resource_policy, :terminal_frontend_failure}
      )

      refute RendererServer.rendering?(renderer)
      assert %{frame_seq: 20} = RendererServer.terminal_failure(renderer)

      RendererServer.cast_snapshot(renderer, Submission.full(%{intent | revision: 203}), 22)
      refute RendererServer.rendering?(renderer)

      echo = %{intent | frame: %{intent.frame | last_input_seq: 12}, revision: 204}
      RendererServer.cast_snapshot(renderer, Submission.full(echo), 23)
      refute RendererServer.rendering?(renderer)
      refute_received {:adaptation_pipeline, _, _, _, _, _}

      changed = %{
        echo
        | frame: %{echo.frame | capabilities: %{echo.frame.capabilities | semantic_ui: true}},
          revision: 205
      }

      RendererServer.cast_snapshot(renderer, Submission.full(changed), 24)
      assert_receive {:adaptation_pipeline, 24, 1, 0, true, true}
      RendererServer.frame_status(renderer, {:frame_applied, 1, 24})
      assert_receive {:render_done, %RenderReceipt{frame_seq: 24, intent_revision: 205}}
      assert RendererServer.terminal_failure(renderer) == nil
    end

    for disposition <- [:terminal_frontend_failure, :adapted_retry] do
      test "#{disposition} without adaptation sends the changed queued successor on the last good base" do
        renderer = start_ack_renderer(self(), pipeline: adaptation_probe_pipeline(self()))
        intent = %{stub_intent() | revision: 300}

        RendererServer.cast_snapshot(renderer, Submission.full(intent), 30)
        assert_receive {:adaptation_pipeline, 30, 1, 0, true, false}
        RendererServer.frame_status(renderer, {:frame_applied, 1, 30})
        assert_receive {:render_done, %RenderReceipt{frame_seq: 30, intent_revision: 300}}

        RendererServer.cast_snapshot(renderer, Submission.full(%{intent | revision: 301}), 31)
        assert_receive {:adaptation_pipeline, 31, 1, 30, false, false}

        frame = %{intent.frame | capabilities: %{intent.frame.capabilities | semantic_ui: true}}
        successor = %{intent | frame: frame, revision: 302}
        RendererServer.cast_snapshot(renderer, Submission.full(successor), 32)

        terminal = {:frame_rejected, 1, 31, 30, :resource_policy, unquote(disposition)}
        RendererServer.frame_status(renderer, terminal)

        assert_receive {:adaptation_pipeline, 32, 1, 30, false, true}

        RendererServer.frame_status(renderer, terminal)
        RendererServer.frame_status(renderer, {:frame_applied, 1, 31})
        send(renderer, {:frame_ack_timeout, 1, 31})

        assert RendererServer.acknowledgement_state(renderer) == {1, 30}
        assert RendererServer.rendering?(renderer)
        assert %{frame_seq: 31} = RendererServer.terminal_failure(renderer)
        refute_received {:render_done, %RenderReceipt{frame_seq: 31}}

        RendererServer.frame_status(renderer, {:frame_applied, 1, 32})
        assert_receive {:render_done, %RenderReceipt{frame_seq: 32, intent_revision: 302}}
        assert RendererServer.acknowledgement_state(renderer) == {1, 32}
        assert RendererServer.terminal_failure(renderer) == nil
        refute RendererServer.rendering?(renderer)
        refute_received {:adaptation_pipeline, _, _, _, _, _}
      end
    end

    test "a queued buffer edit supersedes a terminal frame before Editor receives a buffer observation" do
      {renderer, snapshot, buffer, epoch} = start_warm_resident_renderer(130)
      intent = %{snapshot.intent | revision: 501}

      RendererServer.cast_snapshot(renderer, Submission.full(intent), 4)
      assert_receive {:resident_probe, 4, 1, false, 0, [], ^epoch}

      assert :ok = Minga.Buffer.apply_edit(buffer, 64, 0, 64, 1, "X")
      # Keep the pre-edit buffer version hints. The edit is visible to the
      # renderer's buffer source before any new receipt can reach the Editor.
      RendererServer.cast_snapshot(renderer, Submission.full(%{intent | revision: 502}), 5)

      RendererServer.frame_status(
        renderer,
        {:frame_rejected, 1, 4, 3, :resource_policy, :terminal_frontend_failure}
      )

      assert_receive {:resident_probe, 5, 1, false, 1, [{64, 1, 1}], ^epoch}
      assert RendererServer.acknowledgement_state(renderer) == {1, 3}
      RendererServer.frame_status(renderer, {:frame_applied, 1, 5})
      assert_receive {:render_done, %RenderReceipt{frame_seq: 5, intent_revision: 502}}
      assert RendererServer.acknowledgement_state(renderer) == {1, 5}
    end

    test "the gutter changes after a queued line number option update without a text edit" do
      parent = self()

      pipeline =
        resident_probe_pipeline(parent, fn input, scrolls ->
          scroll = Map.fetch!(scrolls, 1)
          send(parent, {:gutter, input.frame_seq, scroll.line_number_style, scroll.gutter_w})
        end)

      {renderer, snapshot, _buffer, epoch} =
        start_warm_resident_renderer(130, pipeline, fn buffer ->
          assert {:ok, :relative} = Minga.Buffer.set_option(buffer, :line_numbers, :relative)
        end)

      intent = %{snapshot.intent | revision: 601}
      RendererServer.cast_snapshot(renderer, Submission.full(intent), 4)
      assert_receive {:gutter, 4, :relative, gutter_width}
      assert gutter_width > 0
      assert_receive {:resident_probe, 4, 1, false, 0, [], ^epoch}

      assert ^snapshot =
               MingaEditor.Commands.BufferManagement.execute(snapshot, :cycle_line_numbers)

      RendererServer.cast_snapshot(renderer, Submission.full(%{intent | revision: 602}), 5)

      RendererServer.frame_status(
        renderer,
        {:frame_rejected, 1, 4, 3, :resource_policy, :terminal_frontend_failure}
      )

      assert_receive {:gutter, 5, :none, narrower_gutter}
      assert narrower_gutter < gutter_width
      RendererServer.frame_status(renderer, {:frame_applied, 1, 5})
      assert_receive {:render_done, %RenderReceipt{frame_seq: 5, intent_revision: 602}}
    end

    for change <- [:clear, :same_counts, :unchanged] do
      @tag :tmp_dir
      @tag badge_change: change
      test "terminal gating handles a shown unopened file's diagnostic update: #{change}", %{
        tmp_dir: root,
        badge_change: change
      } do
        renderer =
          start_ack_renderer(self(), pipeline: &RenderPipeline.run/1, ack_timeout_ms: 60_000)

        editor = build_editor_state(:tui, renderer)
        diagnostics = editor.render.diagnostics_store
        port = editor.frontend.port_manager
        name = "unopened.ex"
        path = Path.join(root, name)
        uri = SyncServer.path_to_uri(path)

        tree =
          FileTree.put_entries(FileTree.new(root), [
            %{path: path, name: name, dir?: false, depth: 1, last_child?: true, guides: []}
          ])

        file_tree = MingaEditor.State.FileTree.open(editor.workspace.file_tree, tree, nil)
        workspace = MingaEditor.Session.State.set_file_tree(editor.workspace, file_tree)
        state = %{editor | workspace: workspace}

        diagnostic = %Diagnostic{
          range: %{start_line: 0, start_col: 0, end_line: 0, end_col: 1},
          severity: :warning,
          message: "original warning"
        }

        source = :terminal_tree_test
        :ok = Diagnostics.publish(diagnostics, source, uri, [diagnostic])

        intent = Intent.from_editor_state(state, 611)
        assert intent.frame.store_versions.diagnostics == Diagnostics.version(diagnostics)

        first = HeadlessPort.prepare_await(port)
        RendererServer.cast_snapshot(renderer, Submission.full(intent), 1)
        assert {:ok, _screen} = HeadlessPort.collect_frame(first)
        assert %{visible?: true, rows: [%{name: ^name}]} = HeadlessPort.file_tree(port)

        case change do
          :clear ->
            :ok = Diagnostics.clear(diagnostics, source, uri)

          :same_counts ->
            :ok =
              Diagnostics.publish(diagnostics, source, uri, [
                %{diagnostic | message: "updated detail"}
              ])

          :unchanged ->
            :ok
        end

        unblocks? = change in [:clear, :same_counts]
        next = if unblocks?, do: HeadlessPort.prepare_await(port)

        next_intent = Intent.from_editor_state(state, 612)
        assert next_intent.frame.store_versions.diagnostics == Diagnostics.version(diagnostics)
        RendererServer.cast_snapshot(renderer, Submission.full(next_intent), 2)

        RendererServer.frame_status(
          renderer,
          {:frame_rejected, 1, 1, 0, :resource_policy, :terminal_frontend_failure}
        )

        if unblocks? do
          assert {:ok, _screen} = HeadlessPort.collect_frame(next)
          RendererServer.frame_status(renderer, {:frame_applied, 1, 2})
          assert_receive {:render_done, %RenderReceipt{frame_seq: 2, intent_revision: 612}}
          assert RendererServer.acknowledgement_state(renderer) == {1, 2}
        else
          refute RendererServer.rendering?(renderer)
          assert %{frame_seq: 1} = RendererServer.terminal_failure(renderer)
          assert HeadlessPort.frame_count(port) == 1
        end
      end
    end

    test "a locally dropped successor leaves the failed render halted" do
      parent = self()
      probe = adaptation_probe_pipeline(parent)
      search = Minga.Search.IndexGeneration.new(parent, 1, 0, 0)

      pipeline = fn
        %Input{frame_seq: 42} ->
          send(parent, :stale_successor)
          raise MingaEditor.Renderer.StaleSearchError, generation: search

        input ->
          probe.(input)
      end

      renderer = start_ack_renderer(parent, pipeline: pipeline, ack_timeout_ms: 60_000)
      intent = %{stub_intent() | revision: 701}

      RendererServer.cast_snapshot(renderer, Submission.full(intent), 41)
      assert_receive {:adaptation_pipeline, 41, 1, 0, true, false}

      changed_frame = %{
        intent.frame
        | capabilities: %{intent.frame.capabilities | semantic_ui: true}
      }

      successor = %{intent | frame: changed_frame, revision: 702}
      RendererServer.cast_snapshot(renderer, Submission.full(successor), 42)

      RendererServer.frame_status(
        renderer,
        {:frame_rejected, 1, 41, 0, :resource_policy, :terminal_frontend_failure}
      )

      assert_receive :stale_successor
      refute RendererServer.rendering?(renderer)
      assert %{frame_seq: 41} = RendererServer.terminal_failure(renderer)

      RendererServer.cast_snapshot(renderer, Submission.full(%{intent | revision: 703}), 43)
      refute RendererServer.rendering?(renderer)
      refute_received {:adaptation_pipeline, 43, _, _, _, _}

      RendererServer.cast_snapshot(renderer, Submission.full(%{successor | revision: 704}), 44)
      assert_receive {:adaptation_pipeline, 44, 1, 0, true, true}
      assert %{frame_seq: 41} = RendererServer.terminal_failure(renderer)
      RendererServer.frame_status(renderer, {:frame_applied, 1, 44})
      assert_receive {:render_done, %RenderReceipt{frame_seq: 44, intent_revision: 704}}
      assert RendererServer.terminal_failure(renderer) == nil
    end

    test "adapted retry consumes only matching evidence and renders the changed intent" do
      renderer = start_ack_renderer(self(), pipeline: adaptation_probe_pipeline(self()))

      snapshot = stub_snapshot()
      policy = ResourcePolicy.new(1, 64 * 1_048_576, 0, 0)

      snapshot =
        put_frame(snapshot, %{
          snapshot.intent.frame
          | capabilities: %{snapshot.intent.frame.capabilities | resource_policy: policy}
        })

      rejected_intent = snapshot.intent

      adapted_snapshot =
        put_frame(snapshot, %{
          snapshot.intent.frame
          | capabilities: %{snapshot.intent.frame.capabilities | semantic_ui: true}
        })

      adapted_intent = adapted_snapshot.intent

      RendererServer.cast_snapshot(renderer, Submission.full(rejected_intent), 30)
      assert_receive {:adaptation_pipeline, 30, 1, 0, true, false}

      assert RendererServer.record_adaptation(
               renderer,
               1,
               30,
               :frame_bytes,
               1_000,
               1_000,
               Submission.full(adapted_intent)
             ) == :error

      assert RendererServer.record_adaptation(
               renderer,
               1,
               30,
               :frame_commands,
               1_000,
               800,
               Submission.full(adapted_intent)
             ) == :error

      assert RendererServer.record_adaptation(
               renderer,
               2,
               30,
               :frame_bytes,
               1_000,
               800,
               Submission.full(adapted_intent)
             ) == :error

      assert RendererServer.record_adaptation(
               renderer,
               1,
               30,
               :frame_bytes,
               1_000,
               800,
               Submission.full(rejected_intent)
             ) == :error

      assert RendererServer.record_adaptation(
               renderer,
               1,
               30,
               :frame_bytes,
               1_000,
               800,
               Submission.full(adapted_intent)
             ) == :ok

      RendererServer.frame_status(
        renderer,
        {:frame_rejected, 1, 30, 0, :resource_policy, :adapted_retry}
      )

      assert_receive {:adaptation_pipeline, retry_seq, 2, 0, true, true}

      assert retry_seq > 30
      assert RendererServer.acknowledgement_state(renderer) == {2, 0}

      RendererServer.frame_status(
        renderer,
        {:frame_rejected, 2, retry_seq, 0, :resource_policy, :adapted_retry}
      )

      refute RendererServer.rendering?(renderer)

      assert %{frame_seq: ^retry_seq, reason: :resource_policy} =
               RendererServer.terminal_failure(renderer)

      RendererServer.cast_snapshot(
        renderer,
        Submission.full(%{adapted_intent | revision: 401}),
        retry_seq + 1
      )

      refute RendererServer.rendering?(renderer)
      refute_received {:adaptation_pipeline, _, _, _, _, _}
    end

    test "matching recovery preserves the latest coalesced intent and rejects delayed duplicates" do
      renderer = start_ack_renderer(self())

      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 30)
      assert_receive {:ack_pipeline, 30, 1, 0, true}
      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 31)

      assert RendererServer.request_recovery(renderer, 1, 99) == :stale
      assert RendererServer.acknowledgement_state(renderer) == {1, 0}

      assert RendererServer.request_recovery(renderer, 1, 0) == :recovery_started
      assert_receive {:ack_pipeline, 31, 2, 0, true}
      assert RendererServer.acknowledgement_state(renderer) == {2, 0}

      assert RendererServer.request_recovery(renderer, 1, 0) == :stale
      assert RendererServer.request_recovery(renderer, 1, 0) == :stale
      assert RendererServer.acknowledgement_state(renderer) == {2, 0}
      refute_received {:ack_pipeline, _, 3, _, _}
    end

    test "same-intent transient retry preserves adapted variant and blocks chained adaptation" do
      renderer = start_ack_renderer(self())
      rejected_intent = stub_intent()
      policy = ResourcePolicy.new(1, 64 * 1_048_576, 0, 0)

      rejected_intent = %{
        rejected_intent
        | frame: %{
            rejected_intent.frame
            | capabilities: %{rejected_intent.frame.capabilities | resource_policy: policy}
          }
      }

      adapted_intent = %{
        rejected_intent
        | frame: %{
            rejected_intent.frame
            | capabilities: %{rejected_intent.frame.capabilities | semantic_ui: true}
          }
      }

      RendererServer.cast_snapshot(renderer, Submission.full(rejected_intent), 30)
      assert_receive {:ack_pipeline, 30, 1, 0, true}

      assert :ok =
               RendererServer.record_adaptation(
                 renderer,
                 1,
                 30,
                 :frame_bytes,
                 1_000,
                 800,
                 Submission.full(adapted_intent)
               )

      RendererServer.frame_status(
        renderer,
        {:frame_rejected, 1, 30, 0, :resource_policy, :adapted_retry}
      )

      assert_receive {:ack_pipeline, adapted_seq, 2, 0, true}

      # A transient retry on the same adapted intent preserves :adapted variant
      RendererServer.frame_status(
        renderer,
        {:frame_rejected, 2, adapted_seq, 0, :base_sequence_mismatch, :retryable_recovery}
      )

      assert_receive {:ack_pipeline, retry_seq, 3, 0, true}

      assert Call.state(renderer).frame_credit
             |> elem(1)
             |> Map.get(:attempt)
             |> Map.get(:variant) == :adapted

      # Chained adaptation on the already-adapted attempt is refused
      assert :error =
               RendererServer.record_adaptation(
                 renderer,
                 3,
                 retry_seq,
                 :frame_bytes,
                 800,
                 600,
                 Submission.full(stub_intent())
               )

      # Resource policy rejection on an adapted attempt halts terminally
      RendererServer.frame_status(
        renderer,
        {:frame_rejected, 3, retry_seq, 0, :resource_policy, :adapted_retry}
      )

      refute RendererServer.rendering?(renderer)

      assert %{frame_seq: ^retry_seq, reason: :resource_policy} =
               RendererServer.terminal_failure(renderer)

      # Resubmitting the semantic snapshot (with force_keyframe?: false) stays blocked for both intents
      RendererServer.cast_snapshot(renderer, Submission.full(rejected_intent), retry_seq + 1)
      RendererServer.cast_snapshot(renderer, Submission.full(adapted_intent), retry_seq + 2)
      assert RendererServer.acknowledgement_state(renderer) == {3, 0}
      refute RendererServer.rendering?(renderer)
      refute_received {:ack_pipeline, _, _, _, _}

      # A materially distinct newer intent schedules while retaining failed evidence until published
      distinct_intent = %{
        rejected_intent
        | frame: %{rejected_intent.frame | line_spacing: rejected_intent.frame.line_spacing + 0.5}
      }

      RendererServer.cast_snapshot(
        renderer,
        Submission.full(distinct_intent),
        retry_seq + 3
      )

      next_seq = retry_seq + 3
      assert_receive {:ack_pipeline, ^next_seq, 3, 0, true}

      assert %{frame_seq: ^retry_seq, reason: :resource_policy} =
               RendererServer.terminal_failure(renderer)

      RendererServer.frame_status(renderer, {:frame_applied, 3, next_seq})
      assert RendererServer.terminal_failure(renderer) == nil
    end

    test "transient timeout before terminal failure keeps unchanged snapshot blocked" do
      renderer = start_ack_renderer(self())
      intent = stub_intent()

      RendererServer.cast_snapshot(renderer, Submission.full(intent), 30)
      assert_receive {:ack_pipeline, 30, 1, 0, true}

      send(renderer, {:frame_ack_timeout, 1, 30})
      assert_receive {:ack_pipeline, retry_seq, 2, 0, true}

      RendererServer.frame_status(
        renderer,
        {:frame_rejected, 2, retry_seq, 0, :resource_policy, :terminal_frontend_failure}
      )

      assert %{frame_seq: ^retry_seq, reason: :resource_policy} =
               RendererServer.terminal_failure(renderer)

      RendererServer.cast_snapshot(renderer, Submission.full(intent), retry_seq + 1)
      refute RendererServer.rendering?(renderer)
      refute_received {:ack_pipeline, _, _, _, _}
    end

    for disposition <- [:terminal_frontend_failure, :adapted_retry] do
      test "coalesced newer successor renders when the in-flight lease fails terminally (#{disposition})" do
        renderer = start_ack_renderer(self())
        first_intent = stub_intent()

        second_intent = %{
          first_intent
          | frame: %{
              first_intent.frame
              | capabilities: %{first_intent.frame.capabilities | semantic_ui: true}
            }
        }

        RendererServer.cast_snapshot(renderer, Submission.full(first_intent), 30)
        assert_receive {:ack_pipeline, 30, 1, 0, true}

        RendererServer.cast_snapshot(renderer, Submission.full(second_intent), 31)

        RendererServer.frame_status(
          renderer,
          {:frame_rejected, 1, 30, 0, :resource_policy, unquote(disposition)}
        )

        assert_receive {:ack_pipeline, 31, 1, 0, true}
        assert %{frame_seq: 30} = RendererServer.terminal_failure(renderer)
        RendererServer.frame_status(renderer, {:frame_applied, 1, 31})
        assert RendererServer.terminal_failure(renderer) == nil
      end
    end

    test "transient timeout clears orphaned adaptation so the retried full frame can adapt" do
      renderer = start_ack_renderer(self())
      policy = ResourcePolicy.new(1, 64 * 1_048_576, 0, 0)

      rejected_intent = %{
        stub_intent()
        | frame: %{
            stub_intent().frame
            | capabilities: %{stub_intent().frame.capabilities | resource_policy: policy}
          }
      }

      adapted_intent = %{
        rejected_intent
        | frame: %{
            rejected_intent.frame
            | capabilities: %{rejected_intent.frame.capabilities | semantic_ui: true}
          }
      }

      RendererServer.cast_snapshot(renderer, Submission.full(rejected_intent), 30)
      assert_receive {:ack_pipeline, 30, 1, 0, true}

      assert :ok =
               RendererServer.record_adaptation(
                 renderer,
                 1,
                 30,
                 :frame_bytes,
                 1_000,
                 800,
                 Submission.full(adapted_intent)
               )

      send(renderer, {:frame_ack_timeout, 1, 30})
      assert_receive {:ack_pipeline, retry_seq, 2, 0, true}

      assert :ok =
               RendererServer.record_adaptation(
                 renderer,
                 2,
                 retry_seq,
                 :frame_bytes,
                 1_000,
                 800,
                 Submission.full(adapted_intent)
               )
    end

    test "receipt-only submissions preserve recorded adaptation and adapted retry across coalescing and reset fences" do
      parent = self()

      pipeline = fn input ->
        send(parent, {
          :adapted_probe,
          input.frame_seq,
          input.caches.recovery_generation,
          input.intent.frame.capabilities.semantic_ui,
          input.intent.revision,
          input.intent.frame.last_input_seq
        })

        %{
          input
          | frame_admission: :accepted,
            caches: %{
              input.caches
              | last_emitted_frame_seq: input.frame_seq,
                last_frame_keyframe?:
                  input.intent.frame.force_keyframe? or
                    input.caches.last_acknowledged_frame_seq == 0
            }
        }
      end

      renderer = start_ack_renderer(parent, pipeline: pipeline, ack_timeout_ms: 60_000)
      policy = ResourcePolicy.new(1, 64 * 1_048_576, 0, 0)

      rejected_intent = %{
        stub_intent()
        | revision: 1,
          frame: %{
            stub_intent().frame
            | last_input_seq: 10,
              capabilities: %{stub_intent().frame.capabilities | resource_policy: policy}
          }
      }

      adapted_intent = %{
        rejected_intent
        | frame: %{
            rejected_intent.frame
            | capabilities: %{rejected_intent.frame.capabilities | semantic_ui: true}
          }
      }

      echo_update = fn rev, input_seq ->
        %{
          Intent.with_revision(rejected_intent, rev)
          | frame: %{rejected_intent.frame | last_input_seq: input_seq}
        }
      end

      RendererServer.cast_snapshot(renderer, Submission.full(rejected_intent), 30)
      assert_receive {:adapted_probe, 30, 1, false, 1, 10}

      assert :ok =
               RendererServer.record_adaptation(
                 renderer,
                 1,
                 30,
                 :frame_bytes,
                 1_000,
                 800,
                 Submission.full(adapted_intent)
               )

      # Queue both receipt-only updates before the renderer can schedule its adapted retry.
      :ok = :sys.suspend(renderer, Call.timeout())
      RendererServer.cast_snapshot(renderer, Submission.full(echo_update.(2, 11)), 31)

      RendererServer.frame_status(
        renderer,
        {:frame_rejected, 1, 30, 0, :resource_policy, :adapted_retry}
      )

      # Receipt-only submission while the adapted retry is scheduled keeps it :adapted and refreshes bookkeeping
      RendererServer.cast_snapshot(renderer, Submission.full(echo_update.(3, 12)), 32)
      :ok = :sys.resume(renderer, Call.timeout())

      assert_receive {:adapted_probe, retry_seq, 2, true, 3, 12}
      assert RendererServer.acknowledgement_state(renderer) == {2, 0}
      refute_received {:adapted_probe, _, _, false, _, _}

      # A reset fence for materially unchanged work preserves the active :adapted attempt
      :ok =
        RendererServer.reset_connection(
          renderer,
          Submission.full(echo_update.(4, 13)),
          retry_seq + 1
        )

      assert_receive {:adapted_probe, fence_seq, 3, true, 4, 13}
      assert fence_seq > retry_seq
      assert RendererServer.acknowledgement_state(renderer) == {3, 0}
      refute_received {:adapted_probe, _, _, false, _, _}

      RendererServer.frame_status(renderer, {:frame_applied, 3, fence_seq})
      assert_receive {:render_done, %RenderReceipt{frame_seq: ^fence_seq, intent_revision: 4}}
      refute RendererServer.rendering?(renderer)

      # Receipt-only submission BEFORE record_adaptation also succeeds and folds bookkeeping
      second_full = echo_update.(10, 40)
      RendererServer.cast_snapshot(renderer, Submission.full(second_full), fence_seq + 1)
      assert_receive {:adapted_probe, full_seq, 3, false, 10, 40}
      assert full_seq > fence_seq

      RendererServer.cast_snapshot(renderer, Submission.full(echo_update.(11, 41)), full_seq + 1)

      assert :ok =
               RendererServer.record_adaptation(
                 renderer,
                 3,
                 full_seq,
                 :frame_bytes,
                 1_000,
                 800,
                 Submission.full(adapted_intent)
               )

      RendererServer.frame_status(
        renderer,
        {:frame_rejected, 3, full_seq, fence_seq, :resource_policy, :adapted_retry}
      )

      assert_receive {:adapted_probe, second_retry_seq, 4, true, 11, 41}

      # Materially distinct work across a reset fence returns to :full
      distinct_intent = %{
        rejected_intent
        | revision: 12,
          frame: %{
            rejected_intent.frame
            | last_input_seq: 42,
              line_spacing: rejected_intent.frame.line_spacing + 0.5
          }
      }

      :ok =
        RendererServer.reset_connection(
          renderer,
          Submission.full(distinct_intent),
          second_retry_seq + 1
        )

      assert_receive {:adapted_probe, distinct_seq, 5, false, 12, 42}
      assert distinct_seq > second_retry_seq
    end

    test "request_recovery accepts last_rejected_generation while recovery is awaiting_ack and returns stale while scheduled or after publish" do
      renderer = start_ack_renderer(self(), ack_timeout_ms: 60_000)

      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 40)
      assert_receive {:ack_pipeline, 40, 1, 0, true}

      # Before rejection leaves scheduled recovery, force retryable recovery into generation 2
      RendererServer.frame_status(
        renderer,
        {:frame_rejected, 1, 40, 0, :decode_error, :retryable_recovery}
      )

      # While generation 2 is rendered (:awaiting_ack), Retry citing failed generation 1 is accepted
      assert_receive {:ack_pipeline, _recovery_seq, 2, 0, true}
      assert RendererServer.request_recovery(renderer, 1, 0) == :recovery_started
      assert_receive {:ack_pipeline, req_seq, 3, 0, true}

      # Once generation 3 publishes, generation 1 is cleared and :stale
      RendererServer.frame_status(renderer, {:frame_applied, 3, req_seq})
      assert_receive {:render_done, %RenderReceipt{frame_seq: ^req_seq}}
      assert RendererServer.request_recovery(renderer, 1, req_seq) == :stale

      # While scheduled, request_recovery returns :stale even with last_rejected_generation set
      park_in_flight(renderer)
      Call.replace_state(renderer, &%{&1 | last_rejected_generation: 1})
      assert RendererServer.request_recovery(renderer, 1, req_seq) == :stale
    end

    test "window_ref_miss clears last_rejected_generation so stale retry requests stay rejected" do
      ack = acknowledgement_probe_pipeline(self())

      pipeline = fn input ->
        output = ack.(input)

        base_frame_seq =
          if output.caches.last_frame_keyframe?,
            do: 0,
            else: output.caches.last_acknowledged_frame_seq

        %{output | base_frame_seq: base_frame_seq}
      end

      renderer = start_ack_renderer(self(), ack_timeout_ms: 60_000, pipeline: pipeline)

      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 40)
      assert_receive {:ack_pipeline, 40, 1, 0, true}
      RendererServer.frame_status(renderer, {:frame_applied, 1, 40})
      assert_receive {:render_done, %RenderReceipt{frame_seq: 40}}

      RendererServer.cast_snapshot(renderer, Submission.full(revised_intent(1)), 41)
      assert_receive {:ack_pipeline, 41, 1, 40, false}

      Call.replace_state(renderer, &%{&1 | last_rejected_generation: 9})
      RendererServer.frame_status(renderer, {:window_ref_miss, 1, 41, 40, 1})
      assert_receive {:ack_pipeline, retry_seq, 1, 40, false}
      assert retry_seq > 41

      assert RendererServer.request_recovery(renderer, 9, 40) == :stale
    end

    test "scheduled attempts refuse request_recovery as stale before rendering begins" do
      renderer = start_ack_renderer(self())
      park_in_flight(renderer)

      assert RendererServer.request_recovery(renderer, 1, 0) == :stale
      assert RendererServer.acknowledgement_state(renderer) == {1, 0}
      refute_received {:ack_pipeline, _, 2, _, _}
    end

    test "post-spurious-timeout or post-reset recovery accepts last_applied in [rBase, seq)" do
      renderer = start_ack_renderer(self())

      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 10)
      assert_receive {:ack_pipeline, 10, 1, 0, true}
      RendererServer.frame_status(renderer, {:frame_applied, 1, 10})
      assert_receive {:render_done, %RenderReceipt{frame_seq: 10}}

      RendererServer.cast_snapshot(renderer, Submission.full(revised_intent(1)), 11)
      assert_receive {:ack_pipeline, 11, 1, 10, false}

      # Simulate spurious timeout resetting frontend expectations while frontend already applied 10
      # Rejection reporting base 10 (< 11) when lease base was 10, or after reset_connection when rBase=0
      RendererServer.reset_connection(renderer, Submission.full(revised_intent(2)), 12)
      assert_receive {:ack_pipeline, 12, 2, 0, true}

      # Frontend had applied frame 10 before reset, rejects frame 12 reporting last_applied = 10 (>= 0 and < 12)
      RendererServer.frame_status(
        renderer,
        {:frame_rejected, 2, 12, 10, :frame_sequence_not_increasing, :retryable_recovery}
      )

      assert_receive {:ack_pipeline, retry_seq, 3, 0, true}
      assert retry_seq > 12

      # Same range acceptance for request_recovery while awaiting ack on generation 3
      assert RendererServer.request_recovery(renderer, 3, 10) == :recovery_started
      assert_receive {:ack_pipeline, req_seq, 4, 0, true}
      assert req_seq > retry_seq
    end

    test "recovery request while idle is stale" do
      renderer = start_ack_renderer(self())

      assert RendererServer.request_recovery(renderer, 1, 0) == :stale
      assert RendererServer.acknowledgement_state(renderer) == {1, 0}
      refute_received {:ack_pipeline, _, _, _, _}
    end

    test "recovery request after acknowledgement is stale" do
      renderer = start_ack_renderer(self())
      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 40)
      assert_receive {:ack_pipeline, 40, 1, 0, true}
      RendererServer.frame_status(renderer, {:frame_applied, 1, 40})
      assert_receive {:render_done, %RenderReceipt{frame_seq: 40}}

      assert RendererServer.request_recovery(renderer, 1, 40) == :stale
      assert RendererServer.acknowledgement_state(renderer) == {1, 40}
      refute_received {:ack_pipeline, _, 2, _, _}
    end

    test "recovery request after terminal failure is stale" do
      renderer = start_ack_renderer(self())
      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 50)
      assert_receive {:ack_pipeline, 50, 1, 0, true}

      RendererServer.frame_status(
        renderer,
        {:frame_rejected, 1, 50, 0, :resource_policy, :terminal_frontend_failure}
      )

      assert %{frame_seq: 50} = RendererServer.terminal_failure(renderer)
      assert RendererServer.request_recovery(renderer, 1, 0) == :stale
      assert RendererServer.acknowledgement_state(renderer) == {1, 0}
      refute_received {:ack_pipeline, _, 2, _, _}
    end

    test "recovery request from a replaced connection cannot reset its successor" do
      renderer = start_ack_renderer(self())

      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 60)
      assert_receive {:ack_pipeline, 60, 1, 0, true}

      assert :ok = RendererServer.reset_connection(renderer, Submission.full(stub_intent()), 61)
      assert_receive {:ack_pipeline, 61, 2, 0, true}

      assert RendererServer.request_recovery(renderer, 1, 0) == :stale
      assert RendererServer.acknowledgement_state(renderer) == {2, 0}
      refute_received {:ack_pipeline, _, 3, _, _}
    end

    test "Editor forwards keyframe recovery correlation unchanged" do
      renderer = start_ack_renderer(self())
      state = build_editor_state(:tui, renderer)

      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 70)
      assert_receive {:ack_pipeline, 70, 1, 0, true}
      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 71)

      message = {:minga_input, {:request_keyframe, 0, 1}}
      assert {:noreply, ^state} = MingaEditor.handle_info(message, state)

      assert_receive {:ack_pipeline, 71, 2, 0, true}
      assert RendererServer.acknowledgement_state(renderer) == {2, 0}
    end

    test "connection reset clears stale retry exhaustion before recovery" do
      parent = self()
      attempts = start_supervised!({Agent, fn -> 0 end})

      pipeline = fn input ->
        attempt = Agent.get_and_update(attempts, fn count -> {count + 1, count + 1} end)
        send(parent, {:reset_retry_attempt, attempt})

        case attempt do
          1 ->
            raise MingaEditor.Renderer.StaleBufferError,
              buffer: self(),
              expected_version: 0

          2 ->
            input
        end
      end

      renderer = start_renderer(self(), pipeline: pipeline)

      Call.replace_state(
        renderer,
        &%{
          &1
          | frame_credit: {:scheduled, make_ref(), FrameAttempt.new(stub_intent(), 59, 0), 3, nil}
        }
      )

      :ok = RendererServer.reset_connection(renderer, Submission.full(stub_intent()), 60)

      assert_receive {:reset_retry_attempt, 1}
      assert_receive {:reset_retry_attempt, 2}
      assert_receive {:render_done, %RenderReceipt{frame_seq: 60}}
    end

    test "connection reset abandons outstanding credit and resumes from a base-zero keyframe" do
      renderer = start_ack_renderer(self())

      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 50)
      assert_receive {:ack_pipeline, 50, 1, 0, true}
      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 51)

      :ok = RendererServer.reset_connection(renderer, Submission.full(stub_intent()), 60)
      assert_receive {:ack_pipeline, 60, 2, 0, true}
      assert RendererServer.acknowledgement_state(renderer) == {2, 0}
      refute_received {:ack_pipeline, 51, _, _, _}

      RendererServer.frame_status(renderer, {:frame_applied, 1, 50})
      assert RendererServer.acknowledgement_state(renderer) == {2, 0}
      refute_received {:render_done, %RenderReceipt{frame_seq: 50}}

      RendererServer.frame_status(renderer, {:frame_applied, 2, 60})
      assert_receive {:render_done, %RenderReceipt{frame_seq: 60}}

      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 61)
      assert_receive {:ack_pipeline, 61, 2, 60, false}
      assert RendererServer.acknowledgement_state(renderer) == {2, 60}
    end

    test "stale render work queued by pending advance is harmless after connection reset" do
      renderer = start_ack_renderer(self())
      snapshot = stub_snapshot()

      RendererServer.cast_snapshot(renderer, Submission.full(snapshot.intent), 100)
      assert_receive {:ack_pipeline, 100, 1, 0, true}
      RendererServer.cast_snapshot(renderer, Submission.full(snapshot.intent), 101)

      monitor = Process.monitor(renderer)
      :ok = :sys.suspend(renderer)
      RendererServer.frame_status(renderer, {:frame_applied, 1, 100})

      call_ref = make_ref()
      intent = snapshot.intent

      send(
        renderer,
        {:"$gen_call", {self(), call_ref},
         {:reset_connection, Submission.full(intent), 102, System.monotonic_time()}}
      )

      :ok = :sys.resume(renderer)
      assert_receive {^call_ref, :ok}
      assert_receive {:ack_pipeline, 102, 2, 0, true}
      assert RendererServer.acknowledgement_state(renderer) == {2, 0}
      refute_received {:ack_pipeline, 101, _, _, _}
      refute_received {:ack_pipeline, 102, 3, _, _}

      RendererServer.cast_snapshot(renderer, Submission.full(snapshot.intent), 103)
      Call.state(renderer)
      assert RendererServer.acknowledgement_state(renderer) == {2, 0}
      refute_received {:ack_pipeline, 103, _, _, _}
      RendererServer.frame_status(renderer, {:frame_applied, 2, 102})
      assert_receive {:ack_pipeline, 103, 2, 102, false}

      :ok = stop_supervised(RendererServer)
      assert_receive {:DOWN, ^monitor, :process, ^renderer, :shutdown}
    end

    test "window ref miss keeps the acknowledged generation/base and invalidates only its window" do
      renderer = start_ack_renderer(self(), pipeline: targeted_probe_pipeline(self()))
      state = build_editor_state(:tui, nil)
      snapshot = Input.from_editor_state(state)

      RendererServer.cast_snapshot(renderer, Submission.full(snapshot.intent), 40)
      assert_receive {:targeted_pipeline, 40, 1, 0, true, [1]}
      RendererServer.frame_status(renderer, {:frame_applied, 1, 40})
      assert_receive {:render_done, %RenderReceipt{frame_seq: 40}}

      RendererServer.cast_snapshot(renderer, Submission.full(snapshot.intent), 41)
      assert_receive {:targeted_pipeline, 41, 1, 40, false, []}
      RendererServer.frame_status(renderer, {:window_ref_miss, 1, 41, 40, 1})

      assert_receive {:targeted_pipeline, targeted_retry, 1, 40, false, [1]}

      assert targeted_retry > 41
      assert RendererServer.acknowledgement_state(renderer) == {1, 40}
    end

    test "window ref miss on a Task Review pane clears its review encoder cache without replacing sibling panes" do
      alias Minga.Frontend.Adapter.GUI.Caches, as: GuiCaches
      alias Minga.Frontend.Adapter.GUI.TaskReviewEncoder
      alias Minga.RenderModel.UI.TaskReview

      parent = self()
      header_id = {:header, 1}
      file_id = {:file, "lib/a.ex"}

      review_nodes = [
        %{
          id: header_id,
          parent: nil,
          kind: :header,
          line: 0,
          data: %{},
          fields: [
            %{text: "Review", role: :title, range: {0, 6}, action: nil, requires_current?: false}
          ]
        },
        %{
          id: file_id,
          parent: header_id,
          kind: :file,
          line: 1,
          data: %{new_file: true},
          fields: [
            %{
              text: "lib/a.ex",
              role: :file,
              range: {0, 8},
              action: {:disclose, 1},
              requires_current?: false
            }
          ]
        }
      ]

      review_model = %TaskReview{
        window_id: 1,
        generation: 1,
        offer: 10,
        selected_line: 0,
        nodes: review_nodes
      }

      {expected_full_cmd, _fresh_caches} =
        TaskReviewEncoder.encode(review_model, GuiCaches.new())

      assert <<0xB6, _payload_len::32, 1::16, 1::64, 10::64, 0::32, 0::32, 1::8, 2::32,
               nodes_payload::binary>> = expected_full_cmd

      assert byte_size(nodes_payload) > 0

      pipeline = fn input ->
        keyframe? =
          input.intent.frame.force_keyframe? or input.caches.last_acknowledged_frame_seq == 0

        base_frame_seq = if keyframe?, do: 0, else: input.caches.last_acknowledged_frame_seq

        {review_cmd, gui_caches} =
          TaskReviewEncoder.encode(review_model, input.caches.adapter_gui_caches)

        gui_caches =
          if keyframe? do
            %{
              gui_caches
              | last_window_content_epochs: Map.put(gui_caches.last_window_content_epochs, 2, 77),
                last_window_content_fps: Map.put(gui_caches.last_window_content_fps, 2, 888)
            }
          else
            gui_caches
          end

        send(parent, {
          :review_pipeline,
          input.frame_seq,
          input.caches.recovery_generation,
          base_frame_seq,
          review_cmd,
          gui_caches.last_window_content_epochs,
          gui_caches.last_window_content_fps
        })

        %{
          input
          | base_frame_seq: base_frame_seq,
            frame_admission: :accepted,
            caches: %{
              input.caches
              | adapter_gui_caches: gui_caches,
                last_emitted_frame_seq: input.frame_seq,
                last_frame_keyframe?: keyframe?
            }
        }
      end

      renderer = start_ack_renderer(parent, pipeline: pipeline)

      base_intent = %{
        stub_intent()
        | windows: %{1 => manual_window_intent(), 2 => manual_window_intent()}
      }

      RendererServer.cast_snapshot(renderer, Submission.full(base_intent), 40)

      assert_receive {:review_pipeline, 40, 1, 0, ^expected_full_cmd, %{2 => 77}, %{2 => 888}}

      RendererServer.frame_status(renderer, {:frame_applied, 1, 40})
      assert_receive {:render_done, %RenderReceipt{frame_seq: 40}}

      RendererServer.cast_snapshot(renderer, Submission.full(base_intent), 41)
      assert_receive {:review_pipeline, 41, 1, 40, nil, %{2 => 77}, %{2 => 888}}

      RendererServer.frame_status(renderer, {:window_ref_miss, 1, 41, 40, 1})

      assert_receive {:review_pipeline, retry_seq, 1, 40, ^expected_full_cmd, %{2 => 77},
                      %{2 => 888}}

      assert retry_seq > 41
      assert RendererServer.acknowledgement_state(renderer) == {1, 40}
    end
  end

  for render_path <- [:async, :sync] do
    @tag render_path: render_path
    test "#{render_path} encoding refusal leaves credit free and keeps the acknowledged delta base",
         %{
           render_path: render_path
         } do
      {manager, manager_pid, port} = start_readiness_manager(fn _port, _batch, _opts -> true end)
      caps = <<1, 2, 1, 0, 2, 1, 1, 1, 8192::32, 0::32, 0::32, 2, 0, 0>>
      send(manager_pid, {port, {:data, ready_packet(80, 24, caps)}})
      assert Manager.ready?(manager)
      :ok = Manager.subscribe(manager)

      editor = build_editor_state(:gtk, nil, "\tlast good\n\t\tbody")

      frontend = %{
        editor.frontend
        | port_manager: manager,
          capabilities: Manager.capabilities(manager)
      }

      editor = %{editor | frontend: frontend}
      buffer = editor.workspace.buffers.active
      assert {:ok, false} = Minga.Buffer.set_option(buffer, :wrap, false)
      assert {:ok, 4} = Minga.Buffer.set_option(buffer, :tab_width, 4)

      parent = self()

      renderer =
        start_renderer(parent,
          frontend_manager: manager,
          require_ack?: true,
          ack_timeout_ms: 60_000,
          pipeline: fn input ->
            output = RenderPipeline.run(input)
            send(parent, {:encoding_render_finished, input.frame_seq})
            output
          end
        )

      submit = fn -> editor |> Intent.from_editor_state() |> Submission.full() end
      begin_frame = Minga.Protocol.Opcodes.begin_frame()

      RendererServer.cast_snapshot(renderer, submit.(), 1)
      assert_receive {:wire_batch, <<^begin_frame, _::binary>> = good}
      assert {1, 0, generation} = frame_header(good)
      assert_receive {:encoding_render_finished, 1}

      send(manager_pid, {port, {:data, <<0x0A, generation::32, 1::32>>}})
      assert_receive {:minga_input, {:frame_applied, ^generation, 1} = applied}
      RendererServer.frame_status(renderer, applied)
      assert_receive {:render_done, %RenderReceipt{frame_seq: 1}}
      acknowledged_caches = Call.state(renderer).caches

      assert {:ok, 300} = Minga.Buffer.set_option(buffer, :tab_width, 300)

      case render_path do
        :async ->
          :ok = RendererServer.cast_snapshot(renderer, submit.(), 2)

        :sync ->
          assert {:error, %Minga.Frontend.Adapter.GUI.EncodingError{actual: 300}} =
                   RendererServer.render_sync(renderer, submit.(), 2)
      end

      assert_receive {:encoding_render_finished, 2}
      refute RendererServer.rendering?(renderer)
      assert Call.state(renderer).caches == acknowledged_caches
      refute_received {:wire_batch, <<^begin_frame, _::binary>>}
      refute_received {:render_done, %RenderReceipt{frame_seq: 2}}

      assert {:ok, 4} = Minga.Buffer.set_option(buffer, :tab_width, 4)
      assert :ok = Minga.Buffer.Process.replace_content(buffer, "\tnew state\n\t\tbody")
      RendererServer.cast_snapshot(renderer, submit.(), 3)

      assert_receive {:wire_batch, <<^begin_frame, _::binary>> = next}
      assert {3, 1, ^generation} = frame_header(next)
      assert next =~ "new state"
      assert_receive {:encoding_render_finished, 3}

      assert RendererServer.rendering?(renderer)
      assert RendererServer.acknowledgement_state(renderer) == {generation, 1}
      refute_received {:render_done, %RenderReceipt{frame_seq: 3}}

      send(manager_pid, {port, {:data, <<0x0A, generation::32, 3::32>>}})
      assert_receive {:minga_input, {:frame_applied, ^generation, 3} = applied}
      RendererServer.frame_status(renderer, applied)
      assert_receive {:render_done, %RenderReceipt{frame_seq: 3}}
      assert RendererServer.acknowledgement_state(renderer) == {generation, 3}
      refute RendererServer.rendering?(renderer)
    end
  end

  describe "frontend frame byte ceiling" do
    test "an oversized render never reaches the port and a smaller edit applies on the last good base" do
      {manager, manager_pid, port} = start_readiness_manager(fn _port, _batch, _opts -> true end)
      byte_limit = 8_192
      caps = <<1, 2, 1, 0, 2, 1, 1, 1, byte_limit::32, 0::32, 0::32, 2, 0, 0>>
      send(manager_pid, {port, {:data, ready_packet(80, 24, caps)}})
      assert Manager.ready?(manager)

      capabilities = Manager.capabilities(manager)
      assert capabilities.resource_policy.max_frame_bytes == byte_limit

      state = build_editor_state(:gtk, nil, "last good")

      state = %{
        state
        | frontend: %{state.frontend | port_manager: manager, capabilities: capabilities}
      }

      buffer = state.workspace.buffers.active
      {:ok, false} = Minga.Buffer.Process.set_option(buffer, :wrap, false)
      parent = self()

      renderer =
        start_ack_renderer(parent,
          frontend_manager: manager,
          ack_timeout_ms: 60_000,
          pipeline: fn input ->
            output = RenderPipeline.run(input)
            send(parent, {:live_render_finished, input.frame_seq})
            output
          end
        )

      :ok = Manager.subscribe(manager)
      begin_frame = Minga.Protocol.Opcodes.begin_frame()

      RendererServer.cast_snapshot(renderer, Submission.full(Intent.from_editor_state(state)), 1)
      assert_receive {:wire_batch, <<^begin_frame, _::binary>> = good}
      assert {1, 0, generation} = frame_header(good)
      assert byte_size(good) <= byte_limit
      assert good =~ "last good"
      send(manager_pid, {port, {:data, <<0x0A, generation::32, 1::32>>}})
      assert_receive {:minga_input, {:frame_applied, ^generation, 1} = applied}
      RendererServer.frame_status(renderer, applied)
      assert_receive {:render_done, %RenderReceipt{frame_seq: 1}}
      assert_receive {:live_render_finished, 1}

      :ok =
        Minga.Buffer.Process.replace_content(
          buffer,
          String.duplicate(String.duplicate("x", 80) <> "\n", 240)
        )

      RendererServer.cast_snapshot(renderer, Submission.full(Intent.from_editor_state(state)), 2)
      assert_receive {:live_render_finished, 2}
      refute RendererServer.rendering?(renderer)
      assert RendererServer.acknowledgement_state(renderer) == {generation, 1}
      assert Manager.ready?(manager)
      refute_received {:wire_batch, <<^begin_frame, _::binary>>}
      refute_received {:render_done, %RenderReceipt{frame_seq: 2}}

      :ok = Minga.Buffer.Process.replace_content(buffer, "fits again")
      RendererServer.cast_snapshot(renderer, Submission.full(Intent.from_editor_state(state)), 3)
      assert_receive {:wire_batch, <<^begin_frame, _::binary>> = recovered}
      assert {3, 1, ^generation} = frame_header(recovered)
      assert byte_size(recovered) <= byte_limit
      assert recovered =~ "fits again"
      send(manager_pid, {port, {:data, <<0x0A, generation::32, 3::32>>}})
      assert_receive {:minga_input, {:frame_applied, ^generation, 3} = applied}
      RendererServer.frame_status(renderer, applied)
      assert_receive {:render_done, %RenderReceipt{frame_seq: 3}}
      assert RendererServer.acknowledgement_state(renderer) == {generation, 3}
      refute RendererServer.rendering?(renderer)
      refute_received {:wire_batch, <<^begin_frame, _::binary>>}
    end
  end

  describe "frontend readiness" do
    test "an in-place reset does not resend a rejected frame but sends a material successor from base zero" do
      {manager, manager_pid, port, _epoch, renderer, editor, rejection} =
        terminal_readiness_editor()

      %{
        generation: generation,
        frame_seq: rejected_seq,
        last_good_frame_seq: base,
        intent: intent
      } =
        rejection

      # Lose the result for a different intent, leaving the Editor on the rejected material.
      other = put_in(intent.frame.theme.editor.bg, 0x123456)
      background = Protocol.encode_set_window_bg(0x123456)
      RendererServer.cast_snapshot(renderer, Submission.full(other), rejected_seq + 1)
      begin_frame = Minga.Protocol.Opcodes.begin_frame()
      assert_receive {:wire_batch, <<^begin_frame, _::binary>> = lost}
      assert {lost_seq, ^base, ^generation} = frame_header(lost)
      assert_receive {:wire_batch, ^background}
      assert RendererServer.rendering?(renderer)

      # Manager can probe without a renderer retry racing the Editor's Ready handling.
      Manager.report_frame_timeout(manager, generation, lost_seq)
      assert_receive {:wire_reset_probe, reset_epoch}

      send(manager_pid, {port, {:data, ready_packet(80, 24, reset_epoch)}})
      assert_receive {:minga_input, {:ready, 80, 24, 0, :in_place_reset}} = ready
      assert {:noreply, editor} = MingaEditor.handle_info(ready, editor)

      refute RendererServer.rendering?(renderer)
      assert RendererServer.terminal_failure(renderer) == rejection
      assert {reset_generation, 0} = RendererServer.acknowledgement_state(renderer)
      assert reset_generation > generation
      refute_received {:wire_batch, <<^begin_frame, _::binary>>}

      :ok = Minga.Buffer.Process.replace_content(editor.workspace.buffers.active, "new material")
      _editor = MingaEditor.Renderer.render_or_async(editor)
      assert_receive {:wire_batch, <<^begin_frame, _::binary>> = successor}
      assert {successor_seq, 0, ^reset_generation} = frame_header(successor)
      assert successor_seq > lost_seq
      assert successor =~ "new material"

      send(manager_pid, {port, {:data, <<0x0A, reset_generation::32, successor_seq::32>>}})
      assert_receive {:minga_input, {:frame_applied, ^reset_generation, ^successor_seq} = applied}
      assert {:noreply, ^editor} = MingaEditor.handle_info({:minga_input, applied}, editor)
      assert_receive {:render_done, %RenderReceipt{frame_seq: ^successor_seq, keyframe?: true}}
      assert RendererServer.terminal_failure(renderer) == nil
    end

    test "a new connected Manager clears the terminal rejection even though its Ready answers a probe" do
      {manager, first_manager, _port, first_epoch, renderer, editor, rejection} =
        terminal_readiness_editor()

      Process.exit(first_manager, :kill)
      assert_receive {:readiness_port, port}
      assert_receive {:wire_reset_probe, epoch}
      assert epoch != first_epoch
      manager_pid = Process.whereis(manager)
      :ok = Manager.subscribe(manager)

      send(manager_pid, {port, {:data, ready_packet(80, 24, epoch)}})
      assert_receive {:minga_input, {:ready, 80, 24, 0, :new_connection}} = ready
      assert {:noreply, editor} = MingaEditor.handle_info(ready, editor)

      begin_frame = Minga.Protocol.Opcodes.begin_frame()
      assert_receive {:wire_batch, <<^begin_frame, _::binary>> = retried}
      assert {seq, 0, generation} = frame_header(retried)
      assert seq > rejection.frame_seq
      assert retried =~ "rejected material"
      assert RendererServer.terminal_failure(renderer) == nil

      send(manager_pid, {port, {:data, <<0x0A, generation::32, seq::32>>}})
      assert_receive {:minga_input, {:frame_applied, ^generation, ^seq} = applied}
      assert {:noreply, ^editor} = MingaEditor.handle_info({:minga_input, applied}, editor)
      assert_receive {:render_done, %RenderReceipt{frame_seq: ^seq, keyframe?: true}}
    end

    test "a frame refused before ready starts no acknowledgement lease and no recovery" do
      {manager, _manager_pid, _port} =
        start_readiness_manager(fn _port, _batch, _opts -> true end)

      renderer = start_readiness_renderer(manager, ack_timeout_ms: 1)

      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 10)

      assert_receive {:readiness_frame, 10, {:refused, :not_ready}, _revision, true}

      # Recovery can only advance a live frame lease. The refused frame owns no credit.
      assert %{frame_credit: :idle} = Call.state(renderer)
      refute_received {:readiness_frame, _seq, _admission, _revision, _keyframe?}
      refute_received {:wire_batch, _batch}
      refute_received {:render_done, _receipt}
    end

    test "a frame refused after the transport disconnects starts no acknowledgement lease" do
      {manager, manager_pid, port} = start_readiness_manager(fn _port, _batch, _opts -> true end)
      send(manager_pid, {port, {:data, ready_packet(80, 24, 1)}})
      assert Manager.ready?(manager)
      renderer = start_readiness_renderer(manager, ack_timeout_ms: 1)

      send(manager_pid, {port, :eof})
      refute Manager.ready?(manager)

      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 10)

      assert_receive {:readiness_frame, 10, {:refused, :not_ready}, _revision, true}

      # Recovery can only advance a live frame lease. The refused frame owns no credit.
      assert %{frame_credit: :idle} = Call.state(renderer)
      refute_received {:readiness_frame, _seq, _admission, _revision, _keyframe?}
      refute_received {:wire_batch, _batch}
    end

    test "a frame left unwritable by output pressure keeps its acknowledgement lease" do
      {manager, manager_pid, port} =
        start_readiness_manager(fn _port, _batch, _opts -> false end)

      send(manager_pid, {port, {:data, ready_packet(80, 24, 1)}})
      assert Manager.ready?(manager)
      renderer = start_readiness_renderer(manager, ack_timeout_ms: 60_000)

      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 10)
      assert_receive {:readiness_frame, 10, :unwritable, _revision, true}

      assert {:awaiting_ack, %AckLease{attempt: %FrameAttempt{seq: 10}, timer_ref: nil}, nil} =
               Call.state(renderer).frame_credit

      assert Manager.output_pressure(manager).current_frame_seq == 10
      refute_received {:readiness_frame, _seq, _admission, _revision, _keyframe?}
    end

    test "unadmitted expiry recovers its matching lease while admitted expiry is stale and late Port admission arms timeout" do
      {manager, manager_pid, port} =
        start_readiness_manager(fn _port, _batch, _opts -> false end)

      send(manager_pid, {port, {:data, ready_packet(80, 24, 1)}})
      assert Manager.ready?(manager)
      renderer = start_readiness_renderer(manager, ack_timeout_ms: 5_000)

      RendererServer.cast_snapshot(renderer, Submission.full(stub_intent()), 10)
      assert_receive {:readiness_frame, 10, :unwritable, _revision, true}

      # Stale expiry sequence or expired wrong generation is ignored; matching unadmitted attempt recovers
      assert RendererServer.expire_unwritten_frame(renderer, 1, 9) == :stale
      assert RendererServer.expire_unwritten_frame(renderer, 2, 10) == :stale
      assert RendererServer.expire_unwritten_frame(renderer, 1, 10) == :recovery_started

      assert_receive {:readiness_frame, retry_seq, :unwritable, _revision, true}
      assert retry_seq > 10

      # Once admitted at Manager, forwarding :frame_port_admitted arms the result deadline
      RendererServer.frame_port_admitted(renderer, 2, retry_seq)

      assert {:awaiting_ack, %AckLease{attempt: %FrameAttempt{seq: ^retry_seq}, timer_ref: ref},
              nil} =
               Call.state(renderer).frame_credit

      assert is_reference(ref)
      assert RendererServer.expire_unwritten_frame(renderer, 2, retry_seq) == :stale
    end

    test "lost Port-admitted write fences with ResetProbe before emitting the replacement keyframe" do
      {manager, manager_pid, port} =
        start_readiness_manager(fn _port, _batch, _opts -> true end)

      send(manager_pid, {port, {:data, ready_packet(80, 24, 1)}})
      assert Manager.ready?(manager)
      renderer = start_readiness_renderer(manager, ack_timeout_ms: 60_000)

      RendererServer.cast_snapshot(renderer, Submission.full(revised_intent(1)), 10)
      assert_receive {:readiness_frame, 10, :accepted, 1, true}
      assert_receive {:wire_batch, _first}

      assert {:awaiting_ack, %AckLease{generation: 1, timer_ref: timer}, nil} =
               Call.state(renderer).frame_credit

      assert is_reference(timer)
      send(renderer, {:frame_ack_timeout, 1, 10})

      # Recovery sends (2, 11), which Manager fences until the frontend answers the probe.
      assert_receive {:readiness_frame, _seq, {:refused, :not_ready}, 1, true}
      refute Manager.ready?(manager)
      manager_state = Call.state(manager)
      assert manager_state.pending_probe == :sent
      probe_epoch = manager_state.pending_probe_epoch

      # Answering Ready(probe_epoch) unlocks Manager so Editor/Renderer can reset_connection cleanly
      caps = <<1, 2, 1, 0, 1, 0, 1>>
      version = Minga.Protocol.Opcodes.protocol_version()

      send(
        manager_pid,
        {port,
         {:data, <<0x03, 80::16, 24::16, 1, 7, caps::binary, version::16, 0::8, probe_epoch::32>>}}
      )

      assert Manager.ready?(manager)
      :ok = RendererServer.reset_connection(renderer, Submission.full(revised_intent(2)), 20)
      assert_receive {:readiness_frame, recovered_seq, :accepted, 2, true}
      assert_receive {:wire_batch, recovered_batch}
      assert {^recovered_seq, 0, _gen} = frame_header(recovered_batch)
    end

    test "Manager writes a due reset probe even when a stopped Renderer sends no recovery frame" do
      {manager, manager_pid, port} =
        start_readiness_manager(fn _port, _batch, _opts -> true end,
          frame_ack_timeout_ms: :timer.hours(1)
        )

      assert_receive {:wire_reset_probe, 1}
      send(manager_pid, {port, {:data, ready_packet(80, 24, 1)}})
      assert Manager.ready?(manager)

      first_renderer = start_readiness_renderer(manager, ack_timeout_ms: 60_000)

      RendererServer.cast_snapshot(first_renderer, Submission.full(revised_intent(1)), 10)
      assert_receive {:readiness_frame, 10, :accepted, 1, true}
      assert_receive {:wire_batch, _first}
      timeout_token = Call.state(manager_pid).output_pressure.in_flight_timeout_token
      assert is_reference(timeout_token)

      # Deliver the Manager's deadline only after the Renderer has stopped.
      :ok = GenServer.stop(first_renderer, :normal)
      send(manager_pid, {:in_flight_frame_timeout, timeout_token, 1, 10})

      assert_receive {:wire_reset_probe, probe_epoch}
      assert probe_epoch > 1

      # A replacement RendererServer is fenced until the probe is answered.
      replacement_renderer =
        start_readiness_renderer(manager,
          ack_timeout_ms: 60_000,
          id: :replacement_readiness_renderer
        )

      :ok =
        RendererServer.reset_connection(
          replacement_renderer,
          Submission.full(revised_intent(2)),
          20
        )

      assert_receive {:readiness_frame, 20, {:refused, :not_ready}, 2, true}
      refute Manager.ready?(manager)
      refute_received {:wire_reset_probe, _}

      caps = <<1, 2, 1, 0, 1, 0, 1>>
      version = Minga.Protocol.Opcodes.protocol_version()

      send(
        manager_pid,
        {port,
         {:data, <<0x03, 80::16, 24::16, 1, 7, caps::binary, version::16, 0::8, probe_epoch::32>>}}
      )

      assert Manager.ready?(manager)

      :ok =
        RendererServer.reset_connection(
          replacement_renderer,
          Submission.full(revised_intent(3)),
          30
        )

      assert_receive {:readiness_frame, recovered_seq, :accepted, 3, true}
      assert_receive {:wire_batch, recovered_batch}
      assert {^recovered_seq, 0, _gen} = frame_header(recovered_batch)
    end

    test "the first frame after ready is one keyframe of the current intent" do
      {manager, manager_pid, port} =
        start_readiness_manager(fn _port, _batch, _opts -> true end)

      renderer = start_readiness_renderer(manager, ack_timeout_ms: 60_000)

      RendererServer.cast_snapshot(renderer, Submission.full(revised_intent(1)), 10)

      assert_receive {:readiness_frame, 10, {:refused, :not_ready}, 1, true}

      send(manager_pid, {port, {:data, ready_packet(80, 24, 1)}})
      assert Manager.ready?(manager)

      # The Editor answers `ready` with a connection reset carrying its current intent.
      :ok = RendererServer.reset_connection(renderer, Submission.full(revised_intent(2)), 20)

      assert_receive {:readiness_frame, seq, :accepted, 2, true}
      assert_receive {:wire_batch, batch}
      assert {^seq, 0, generation} = frame_header(batch)

      Call.state(renderer)
      assert %{in_flight: %{frame_seq: ^seq}} = Manager.output_pressure(manager)
      refute_received {:readiness_frame, _seq, _admission, _revision, _keyframe?}
      refute_received {:wire_batch, _batch}

      send(manager_pid, {port, {:data, <<0x0A, generation::32, seq::32>>}})
      RendererServer.frame_status(renderer, {:frame_applied, generation, seq})

      assert_receive {:render_done, %RenderReceipt{frame_seq: ^seq, keyframe?: true}}
    end
  end

  describe "resident keyframe recovery" do
    test "connection reset materializes every warm resident row then resumes targeted deltas" do
      {renderer, snapshot, buffer, epoch} = start_warm_resident_renderer(130)
      attach_line_fetch_handler(buffer)

      :ok = RendererServer.reset_connection(renderer, Submission.full(snapshot.intent), 10)

      assert_receive {:resident_probe, 10, 2, true, 130, nil, fresh_epoch}

      assert fresh_epoch > epoch

      assert_receive {:line_fetch, %{lines_fetched: 130}, %{full_residence?: true}}

      RendererServer.frame_status(renderer, {:frame_applied, 2, 10})

      assert_receive {:render_done, %RenderReceipt{frame_seq: 10, keyframe?: true}}

      :ok = Minga.Buffer.Process.move_to(buffer, {64, 0})
      :ok = Minga.Buffer.Process.insert_text(buffer, "Z")
      RendererServer.cast_snapshot(renderer, Submission.full(snapshot.intent), 11)

      assert_receive {:resident_probe, 11, 2, false, 1, [{64, 1, 1}], ^fresh_epoch}
    end

    test "stale retry keeps separated structural edits as two splices and sends no rows between them" do
      gate = start_supervised!({Agent, fn -> :pause_once end})
      pipeline = stale_once_resident_probe_pipeline(self(), gate)
      {renderer, snapshot, buffer, epoch} = start_warm_resident_renderer(300, pipeline)

      :ok = Minga.Buffer.Process.move_to(buffer, {0, 0})
      :ok = Minga.Buffer.Process.insert_text(buffer, "first\n")
      RendererServer.cast_snapshot(renderer, Submission.full(snapshot.intent), 20)

      assert_receive {:resident_probe_paused, 20}
      :ok = Minga.Buffer.Process.move_to(buffer, {100, 0})
      :ok = Minga.Buffer.Process.insert_text(buffer, "second\n")
      send(renderer, :continue_resident_probe)

      assert_receive {:resident_probe, 20, 1, false, 4, [{0, 1, 2}, {99, 1, 2}], ^epoch}

      RendererServer.frame_status(renderer, {:frame_applied, 1, 20})
      assert_receive {:render_done, %RenderReceipt{frame_seq: 20}}
    end

    test "an intervening distant edit preserves the exact consumed gutter until the next acknowledgement" do
      parent = self()

      pipeline =
        resident_probe_pipeline(
          parent,
          fn input, scrolls ->
            if input.frame_seq == 20 do
              source = scrolls[1].window.source_authorship
              send(parent, {:authorship_paused, source.lease})
              receive do: (:continue_authorship -> :ok)
            end
          end,
          fn seq, model ->
            if seq in [2, 20, 21], do: send(parent, {:authorship_model, seq, model})
          end
        )

      seed = fn buffer ->
        assert :ok =
                 Minga.Buffer.apply_edit(
                   buffer,
                   40,
                   0,
                   40,
                   0,
                   "X",
                   EditSource.minga("task", "insert")
                 )

        assert :ok =
                 Minga.Buffer.apply_edit(
                   buffer,
                   200,
                   0,
                   200,
                   0,
                   "Y",
                   EditSource.minga("task", "far")
                 )

        assert :ok =
                 Minga.Buffer.apply_edit(
                   buffer,
                   220,
                   0,
                   220,
                   0,
                   "",
                   EditSource.minga("other", "delete")
                 )
      end

      {renderer, snapshot, buffer, epoch} = start_warm_resident_renderer(300, pipeline, seed)
      assert_receive {:authorship_model, 2, initial}

      assert [{:text, head, {40, 0}, 40}, {:text, far, {200, 0}, 200}, {:gap, gap, {220, 0}}] =
               Authorship.regions(initial.gutter.authorship)

      :ok = Minga.Buffer.move_to(buffer, {40, 0})
      :ok = Minga.Buffer.insert_text(buffer, "!")
      expected_a = String.split(Minga.Buffer.content(buffer), "\n")
      :erlang.trace(buffer, true, [:receive, {:tracer, self()}])

      RendererServer.cast_snapshot(renderer, Submission.full(snapshot.intent), 20)
      assert_receive {:authorship_paused, lease_a}
      assert {:ok, fresh_a} = Minga.Buffer.render_review_regions(buffer, lease_a, [{0, 299}])
      :ok = Minga.Buffer.move_to(buffer, {100, 0})
      :ok = Minga.Buffer.insert_text(buffer, "distant\n")
      expected_b = String.split(Minga.Buffer.content(buffer), "\n")
      send(renderer, :continue_authorship)

      assert_receive {:authorship_model, 20, frame_a}

      assert_receive {:resident_probe, 20, 1, false, 1, [{40, 1, 1}], ^epoch}

      assert frame_a.gutter.authorship.lease == lease_a
      assert {:text, head, {40, 1}, 40} in fresh_a
      assert {:gap, gap, {220, 0}} in fresh_a
      assert {:text, far, {200, 0}, 200} in fresh_a

      assert {:error, :stale_selection} =
               Minga.Buffer.prepare_review(
                 buffer,
                 {:presented_ribbon, lease_a, {:text, head, {40, 1}}}
               )

      rows_a =
        assert_authorship_frame(
          initial.rows,
          initial.gutter.authorship,
          frame_a,
          expected_a,
          fresh_a
        )

      RendererServer.frame_status(renderer, {:frame_applied, 1, 20})
      assert_receive {:render_done, %RenderReceipt{frame_seq: 20}}
      assert_one_authorship_consume(buffer, renderer)

      RendererServer.cast_snapshot(renderer, Submission.full(snapshot.intent), 21)
      assert_receive {:authorship_model, 21, frame_b}

      assert_receive {:resident_probe, 21, 1, false, 2, [{100, 1, 2}], ^epoch}

      assert {:ok, fresh_b} =
               Minga.Buffer.render_review_regions(buffer, frame_b.gutter.authorship.lease, [
                 {0, 300}
               ])

      assert {:gap, gap, {221, 0}} in fresh_b
      assert {:text, far, {201, 0}, 201} in fresh_b
      assert_authorship_frame(rows_a, frame_a.gutter.authorship, frame_b, expected_b, fresh_b)
      RendererServer.frame_status(renderer, {:frame_applied, 1, 21})
      assert_receive {:render_done, %RenderReceipt{frame_seq: 21}}
      assert_one_authorship_consume(buffer, renderer)
      :erlang.trace(buffer, false, [:receive])
    end

    test "transaction recovery materializes every warm resident row then resumes targeted deltas" do
      {renderer, snapshot, buffer, epoch} = start_warm_resident_renderer(130)
      attach_line_fetch_handler(buffer)

      RendererServer.cast_snapshot(renderer, Submission.full(snapshot.intent), 20)
      assert_receive {:resident_probe, 20, 1, false, 0, [], ^epoch}
      assert_receive {:line_fetch, %{lines_fetched: 24}, %{full_residence?: true}}

      reject_base_sequence_mismatch(renderer, 1, 20, 3)

      assert_receive {:resident_probe, retry_seq, 2, true, 130, nil, fresh_epoch}

      assert fresh_epoch > epoch

      assert_receive {:line_fetch, %{lines_fetched: 130}, %{full_residence?: true}}
      assert retry_seq > 20
      RendererServer.frame_status(renderer, {:frame_applied, 2, retry_seq})

      assert_receive {:render_done, %RenderReceipt{frame_seq: ^retry_seq, keyframe?: true}}

      :ok = Minga.Buffer.Process.move_to(buffer, {64, 0})
      :ok = Minga.Buffer.Process.insert_text(buffer, "Z")
      RendererServer.cast_snapshot(renderer, Submission.full(snapshot.intent), 30)

      assert_receive {:resident_probe, 30, 2, false, 1, [{64, 1, 1}], ^fresh_epoch}
    end
  end

  describe "render_or_async dispatch" do
    test "non-headless render without Renderer.Server fails closed" do
      state = build_editor_state(:tui, nil)
      assert Minga.Test.HeadlessPort.frame_count(state.frontend.port_manager) == 0

      result = MingaEditor.Renderer.render_buffer(state)

      assert result == state
      assert result.render.renderer == nil
      assert Minga.Test.HeadlessPort.frame_count(state.frontend.port_manager) == 0
    end

    test "non-headless backend with renderer dispatches asynchronously" do
      renderer = start_renderer(self(), pipeline: & &1)
      state = build_editor_state(:tui, renderer)

      result = MingaEditor.Renderer.render_or_async(state)

      assert result.render.render_correlation.latest_intent_revision ==
               state.render.render_correlation.latest_intent_revision + 1

      # The submission also tells the parser pool and language server coordinator which buffers are shown.
      visible = MapSet.new([state.workspace.buffers.active])
      assert result.parser.visible_sent == visible
      assert result.lsp == %{state.lsp | visible_buffers: visible}
      assert_received {:"$gen_cast", {:visible_buffers, ^visible}}
      assert %{result | render: state.render, parser: state.parser, lsp: state.lsp} == state

      assert_receive {:render_done, %RenderReceipt{}}
    end

    test "traditional launchpad render correlates before a normal async render" do
      renderer = start_ack_renderer(self())
      state = build_editor_state(:tui, renderer)
      launchpad = MingaEditor.State.enter_empty_state(state)
      assert launchpad.workspace.buffers.active == nil

      rendered_launchpad = MingaEditor.Renderer.render_or_async(launchpad)
      assert rendered_launchpad.render.render_correlation.latest_intent_revision == 1

      assert_receive {:ack_pipeline, launchpad_seq, 1, 0, true}
      RendererServer.frame_status(renderer, {:frame_applied, 1, launchpad_seq})

      assert_receive {:render_done,
                      %RenderReceipt{frame_seq: ^launchpad_seq, intent_revision: 1} = receipt}

      assert {integrated_launchpad, :applied} =
               MingaEditor.State.integrate_renderer_receipt(
                 rendered_launchpad,
                 receipt,
                 RenderReceipt.read_buffer_revisions(receipt)
               )

      normal = %{state | render: integrated_launchpad.render}
      rendered_normal = MingaEditor.Renderer.render_or_async(normal)
      assert rendered_normal.render.render_correlation.latest_intent_revision == 2

      assert_receive {:ack_pipeline, normal_seq, 1, ^launchpad_seq, false}

      RendererServer.frame_status(renderer, {:frame_applied, 1, normal_seq})

      assert_receive {:render_done,
                      %RenderReceipt{frame_seq: ^normal_seq, intent_revision: 2} = normal_receipt}

      assert {_integrated_normal, :applied} =
               MingaEditor.State.integrate_renderer_receipt(
                 rendered_normal,
                 normal_receipt,
                 RenderReceipt.read_buffer_revisions(normal_receipt)
               )
    end

    test "direct non-headless render keeps delta-base advancement behind frontend acknowledgement" do
      renderer = start_ack_renderer(self())
      state = build_editor_state(:tui, renderer)
      intent = Intent.from_editor_state(state)

      RendererServer.cast_snapshot(renderer, Submission.full(intent), 13)
      assert_receive {:ack_pipeline, 13, 1, 0, true}
      RendererServer.frame_status(renderer, {:frame_applied, 1, 13})

      assert_receive {:render_done, %RenderReceipt{frame_seq: 13, keyframe?: true}}

      result = MingaEditor.Renderer.render_buffer(state)
      assert result.render.render_correlation.latest_intent_revision == 1

      assert_receive {:ack_pipeline, direct_seq, 1, 13, false}
      assert RendererServer.rendering?(renderer)
      refute_received {:render_done, %RenderReceipt{frame_seq: ^direct_seq}}

      RendererServer.frame_status(renderer, {:frame_applied, 1, direct_seq})

      assert_receive {:render_done,
                      %RenderReceipt{
                        frame_seq: ^direct_seq,
                        keyframe?: false,
                        intent_revision: 1
                      } = direct_receipt}

      assert {integrated, :applied} =
               MingaEditor.State.integrate_renderer_receipt(
                 result,
                 direct_receipt,
                 RenderReceipt.read_buffer_revisions(direct_receipt)
               )

      next = MingaEditor.Renderer.render_or_async(integrated)
      assert_receive {:ack_pipeline, next_seq, 1, ^direct_seq, false}
      RendererServer.frame_status(renderer, {:frame_applied, 1, next_seq})

      assert_receive {:render_done,
                      %RenderReceipt{frame_seq: ^next_seq, intent_revision: 2} = next_receipt}

      assert {_integrated, :applied} =
               MingaEditor.State.integrate_renderer_receipt(
                 next,
                 next_receipt,
                 RenderReceipt.read_buffer_revisions(next_receipt)
               )

      assert next.render.render_correlation.latest_intent_revision == 2
    end

    test "keyframe handoff survives a superseding intent without forcing another keyframe" do
      renderer = start_ack_renderer(self())
      state = build_editor_state(:tui, renderer)
      correlation = RenderCorrelation.request_keyframe(state.render.render_correlation)
      state = %{state | render: Render.accept_correlation(state.render, correlation)}

      recovered = MingaEditor.Renderer.render_or_async(state)
      refute recovered.render.render_correlation.keyframe_pending?

      assert_receive {:ack_pipeline, first_seq, 2, 0, true}

      superseding = MingaEditor.Renderer.render_or_async(recovered)
      refute superseding.render.render_correlation.keyframe_pending?

      RendererServer.frame_status(renderer, {:frame_applied, 2, first_seq})

      assert_receive {:render_done, %RenderReceipt{frame_seq: ^first_seq, keyframe?: true}}

      assert_receive {:ack_pipeline, second_seq, 2, ^first_seq, false}
      RendererServer.frame_status(renderer, {:frame_applied, 2, second_seq})

      assert_receive {:render_done, %RenderReceipt{frame_seq: ^second_seq, keyframe?: false}}
    end

    test "consecutive headless renders reuse renderer-process cache and consume targeted deltas" do
      state = build_editor_state(:headless, nil)

      capabilities = %{
        state.frontend.capabilities
        | frontend_type: :native_gui,
          float_support: :native,
          text_rendering: :proportional,
          semantic_ui: true
      }

      state = %{state | frontend: %{state.frontend | capabilities: capabilities}}

      assert Minga.Test.HeadlessPort.frame_count(state.frontend.port_manager) == 0

      result = MingaEditor.Renderer.render_or_async(state)

      assert result.render.layout != nil
      assert Minga.Test.HeadlessPort.frame_count(state.frontend.port_manager) > 0

      editor_window = Map.fetch!(result.workspace.windows.map, result.workspace.windows.active)
      assert %MingaEditor.Window{} = editor_window
      assert %MingaEditor.Window.RenderCache{} = editor_window.render_cache
      refute Map.has_key?(editor_window.render_cache, :retained_rows)

      repeated = MingaEditor.Renderer.render_or_async(result)
      assert repeated.workspace.windows.map == result.workspace.windows.map
      assert repeated.render.renderer == result.render.renderer
      refute Map.has_key?(Map.from_struct(repeated), :caches)

      resident_before = Call.state(repeated.render.renderer).resident_windows[1]

      identity_before =
        MingaEditor.Renderer.WindowCache.line_identity(resident_before.render_cache)

      ids_before = LineIdentity.source_ids(identity_before)
      epoch_before = resident_before.render_cache.content_epoch
      buffer = repeated.workspace.buffers.active
      :ok = Minga.Buffer.move_to(buffer, {0, 0})
      :ok = Minga.Buffer.insert_text(buffer, "Z")

      edited = MingaEditor.Renderer.render_or_async(repeated)
      resident_after = Call.state(edited.render.renderer).resident_windows[1]
      identity_after = MingaEditor.Renderer.WindowCache.line_identity(resident_after.render_cache)

      assert edited.render.renderer == repeated.render.renderer
      assert LineIdentity.source_ids(identity_after) == ids_before
      assert resident_after.render_cache.content_epoch == epoch_before

      assert resident_after.last_version == Minga.Buffer.version(buffer)

      assert resident_after.render_cache.pending_edit_deltas == []
      assert {:ok, []} = Minga.Buffer.consume_edit_deltas(buffer, :renderer)

      confirmed = MingaEditor.Renderer.render_or_async(edited)
      frontend_window = Call.state(confirmed.frontend.port_manager).windows[1]

      assert confirmed.render.renderer == edited.render.renderer
      assert [row] = frontend_window.rows
      assert row.text == "Ztest"
    end

    test "non-headless synchronous shells retain acknowledgement ownership during keyframe reset" do
      renderer = start_ack_renderer(self())
      state = build_sync_shell_state(renderer)
      correlation = RenderCorrelation.request_keyframe(state.render.render_correlation)
      state = %{state | render: Render.accept_correlation(state.render, correlation)}

      result = MingaEditor.Renderer.render_or_async(state)
      refute result.render.render_correlation.keyframe_pending?

      assert_receive {:ack_pipeline, frame_seq, 2, 0, true}

      superseding = MingaEditor.Renderer.render_or_async(result)
      refute superseding.render.render_correlation.keyframe_pending?

      assert {:awaiting_ack, %AckLease{attempt: %FrameAttempt{seq: ^frame_seq}}, %FrameAttempt{}} =
               Call.state(renderer).frame_credit

      refute_received {:render_done, _receipt}

      RendererServer.frame_status(renderer, {:frame_applied, 2, frame_seq})

      assert_receive {:render_done, %RenderReceipt{frame_seq: ^frame_seq, keyframe?: true}}

      assert_receive {:ack_pipeline, next_seq, 2, ^frame_seq, false}
      RendererServer.frame_status(renderer, {:frame_applied, 2, next_seq})

      assert_receive {:render_done, %RenderReceipt{frame_seq: ^next_seq, keyframe?: false}}
    end

    test "shells that opt out of async rendering render synchronously even when a renderer pid is present" do
      renderer = start_renderer(self())
      state = build_sync_shell_state(renderer)

      result = MingaEditor.Renderer.render_or_async(state)

      visible = MapSet.new([state.workspace.buffers.active])
      assert result.lsp == %{state.lsp | visible_buffers: visible}
      assert %{result | parser: state.parser, lsp: state.lsp} == state
      assert_received :fake_shell_rendered
      refute RendererServer.rendering?(renderer)
      refute_received {:render_done, _writeback}
    end
  end

  defp start_warm_resident_renderer(line_count, pipeline \\ nil, seed \\ fn _ -> :ok end) do
    content = Enum.map_join(0..(line_count - 1), "\n", &"line #{&1}")
    state = build_editor_state(:tui, nil, content)
    buffer = state.workspace.buffers.active
    {:ok, false} = Minga.Buffer.Process.set_option(buffer, :wrap, false)
    seed.(buffer)

    capabilities = %{
      state.frontend.capabilities
      | frontend_type: :native_gui,
        float_support: :native,
        text_rendering: :proportional,
        semantic_ui: true
    }

    state = %{state | frontend: %{state.frontend | capabilities: capabilities}}
    snapshot = Input.from_editor_state(state)
    renderer = start_ack_renderer(self(), pipeline: pipeline || resident_probe_pipeline(self()))

    RendererServer.cast_snapshot(renderer, Submission.full(snapshot.intent), 1)

    assert_receive {:resident_probe, 1, 1, true, _first_rows, nil, _first_epoch}

    RendererServer.frame_status(renderer, {:frame_applied, 1, 1})
    assert_receive {:render_done, %RenderReceipt{frame_seq: 1}}

    RendererServer.cast_snapshot(renderer, Submission.full(snapshot.intent), 2)

    assert_receive {:resident_probe, 2, 1, false, ^line_count, nil, epoch}

    RendererServer.frame_status(renderer, {:frame_applied, 1, 2})
    assert_receive {:render_done, %RenderReceipt{frame_seq: 2}}

    RendererServer.cast_snapshot(renderer, Submission.full(snapshot.intent), 3)
    assert_receive {:resident_probe, 3, 1, false, 0, [], ^epoch}
    RendererServer.frame_status(renderer, {:frame_applied, 1, 3})
    assert_receive {:render_done, %RenderReceipt{frame_seq: 3}}

    {renderer, snapshot, buffer, epoch}
  end

  defp stale_once_resident_probe_pipeline(parent, gate) do
    delegate = resident_probe_pipeline(parent)

    fn input ->
      maybe_pause_resident_probe(input, parent, gate)
      delegate.(input)
    end
  end

  defp maybe_pause_resident_probe(%{frame_seq: 20} = input, parent, gate) do
    gate
    |> Agent.get_and_update(fn
      :pause_once -> {:pause, :open}
      :open -> {:continue, :open}
    end)
    |> handle_resident_probe_gate(input, parent)
  end

  defp maybe_pause_resident_probe(_input, _parent, _gate), do: :ok

  defp handle_resident_probe_gate(:continue, _input, _parent), do: :ok

  defp handle_resident_probe_gate(:pause, input, parent) do
    send(parent, {:resident_probe_paused, input.frame_seq})

    receive do
      :continue_resident_probe -> :ok
    end

    raise MingaEditor.Renderer.StaleBufferError,
      buffer: input.workspace.buffers.active,
      expected_version: 1
  end

  defp resident_probe_pipeline(
         parent,
         before_content \\ fn _, _ -> :ok end,
         after_content \\ fn _, _ -> :ok end
       ) do
    fn input ->
      input = RenderPipeline.compute_layout(input)
      layout = Layout.get(input)

      {prefetched, input} =
        MingaEditor.RenderPipeline.BufferPrefetch.prefetch_scrolls(input, layout)

      {scrolls, input} =
        MingaEditor.RenderPipeline.Scroll.scroll_windows(input, layout, prefetched)

      before_content.(input, scrolls)

      {contents, _cursor, output} = Content.build_content(input, scrolls)
      model = contents |> List.first() |> Map.fetch!(:models) |> List.first()
      after_content.(input.frame_seq, model)

      keyframe? =
        input.intent.frame.force_keyframe? or input.caches.last_acknowledged_frame_seq == 0

      splices =
        if model.row_delta do
          Enum.map(model.row_delta.splices, fn splice ->
            {splice.start_index, splice.delete_count, length(splice.insert_rows)}
          end)
        end

      send(parent, {
        :resident_probe,
        input.frame_seq,
        input.caches.recovery_generation,
        keyframe?,
        length(model.rows),
        splices,
        model.content_epoch
      })

      %{
        output
        | frame_admission: :accepted,
          caches: %{
            output.caches
            | last_emitted_frame_seq: input.frame_seq,
              last_frame_keyframe?: keyframe?
          }
      }
    end
  end

  defp assert_authorship_frame(rows, previous, frame, expected_text, expected_marks) do
    rows =
      Enum.reduce(Enum.reverse(frame.row_delta.splices), rows, fn splice, rows ->
        Enum.take(rows, splice.start_index) ++
          splice.insert_rows ++
          Enum.drop(rows, splice.start_index + splice.delete_count)
      end)

    assert Enum.map(rows, & &1.text) == expected_text

    assert {:patch, _, _, added, removed, _labels_update} =
             Authorship.update(previous, frame.gutter.authorship)

    applied =
      previous
      |> Authorship.regions()
      |> MapSet.new()
      |> MapSet.difference(MapSet.new(removed))
      |> MapSet.union(MapSet.new(added))

    assert applied == MapSet.new(expected_marks)
    assert MapSet.new(Authorship.regions(frame.gutter.authorship)) == applied
    rows
  end

  defp assert_one_authorship_consume(buffer, renderer) do
    ref = :erlang.trace_delivered(buffer)
    assert_receive {:trace_delivered, ^buffer, ^ref}
    calls = collect_authorship_calls(buffer, renderer, [])
    assert Enum.count(calls, &match?({:renderer_consume, _, _}, &1)) == 1
    refute Enum.any?(calls, &match?({:render_review_regions, _, _}, &1))

    refute Enum.any?(calls, fn
             {:render_lines, _, _, count} -> count >= 300
             _ -> false
           end)
  end

  defp collect_authorship_calls(buffer, renderer, acc) do
    receive do
      {:trace, ^buffer, :receive, {:"$gen_call", {^renderer, _}, message}} ->
        collect_authorship_calls(buffer, renderer, [message | acc])

      {:trace, ^buffer, :receive, _} ->
        collect_authorship_calls(buffer, renderer, acc)
    after
      0 -> acc
    end
  end

  defp start_renderer(editor_pid, opts \\ []) do
    opts =
      [name: nil, editor_pid: editor_pid]
      |> Keyword.merge(opts)
      |> Keyword.put_new_lazy(:recovery_reserver, &recovery_reserver/0)

    start_supervised!({RendererServer, opts})
  end

  defp start_ack_renderer(editor_pid, opts \\ []) do
    pipeline = Keyword.get(opts, :pipeline, acknowledgement_probe_pipeline(editor_pid))
    start_renderer(editor_pid, Keyword.merge(opts, pipeline: pipeline, require_ack?: true))
  end

  defp recovery_reserver do
    counter = :atomics.new(1, [])
    fn -> {:atomics.add_get(counter, 1, 1), 1} end
  end

  defp acknowledgement_probe_pipeline(parent) do
    fn input ->
      keyframe? =
        input.intent.frame.force_keyframe? or input.caches.last_acknowledged_frame_seq == 0

      send(parent, {
        :ack_pipeline,
        input.frame_seq,
        input.caches.recovery_generation,
        input.caches.last_acknowledged_frame_seq,
        keyframe?
      })

      %{
        input
        | frame_admission: :accepted,
          caches: %{
            input.caches
            | last_emitted_frame_seq: input.frame_seq,
              last_frame_keyframe?: keyframe?
          }
      }
    end
  end

  defp pending_window_delta_probe_pipeline(parent) do
    fn input ->
      send(parent, {:pending_window_deltas, input.frame_seq, [1, 2]})
      input |> put_pending_window_deltas() |> put_emitted_frame_seq()
    end
  end

  defp first_generation_pending_delta_pipeline(parent) do
    acknowledge = acknowledgement_probe_pipeline(parent)

    fn input ->
      output = acknowledge.(input)

      if input.caches.recovery_generation == 1,
        do: put_pending_window_deltas(output),
        else: output
    end
  end

  defp put_pending_window_deltas(input) do
    %GUICaches{} = adapter_gui_caches = input.caches.adapter_gui_caches

    adapter_gui_caches = %GUICaches{
      adapter_gui_caches
      | last_window_content_fps: %{1 => 101, 2 => 202},
        pending_window_delta_ids: MapSet.new([1, 2])
    }

    %{input | caches: %{input.caches | adapter_gui_caches: adapter_gui_caches}}
  end

  defp put_emitted_frame_seq(input),
    do: %{
      input
      | frame_admission: :accepted,
        caches: %{input.caches | last_emitted_frame_seq: input.frame_seq}
    }

  defp adaptation_probe_pipeline(parent) do
    fn input ->
      keyframe? =
        input.intent.frame.force_keyframe? or input.caches.last_acknowledged_frame_seq == 0

      send(parent, {
        :adaptation_pipeline,
        input.frame_seq,
        input.caches.recovery_generation,
        input.caches.last_acknowledged_frame_seq,
        keyframe?,
        input.intent.frame.capabilities.semantic_ui
      })

      %{
        input
        | frame_admission: :accepted,
          caches: %{
            input.caches
            | last_emitted_frame_seq: input.frame_seq,
              last_frame_keyframe?: keyframe?
          }
      }
    end
  end

  defp lineage_probe_pipeline(parent) do
    fn input -> %{update_lineage(input, parent) | frame_admission: :accepted} end
  end

  defp failing_lineage_probe_pipeline(parent, failure_mode) do
    fn input ->
      output = update_lineage(input, parent)

      should_fail? =
        Agent.get_and_update(failure_mode, fn
          :fail_once -> {true, :succeed}
          :succeed -> {false, :succeed}
        end)

      maybe_fail_lineage_pipeline(output, should_fail?)
    end
  end

  defp maybe_fail_lineage_pipeline(_output, true),
    do: raise("deliberate lineage pipeline failure")

  defp maybe_fail_lineage_pipeline(output, false), do: output

  defp update_lineage(input, parent) do
    {window_id, window} = Enum.at(input.windows.map, 0)
    input_identity = Window.line_identity(window)
    input_ids = if input_identity, do: LineIdentity.source_ids(input_identity), else: nil
    input_sequence = window.render_cache.applied_change_sequence

    expected_revision = Window.expected_buffer_revision(window)
    {:buffer, buffer} = window.content
    {:ok, snapshot} = Minga.Buffer.render_lines(buffer, expected_revision, 0, 0)
    updated_window = Window.sync_line_identity(window, snapshot)
    output_identity = Window.line_identity(updated_window)

    send(parent, {
      :lineage_probe,
      input.frame_seq,
      input_ids,
      input_sequence,
      LineIdentity.source_ids(output_identity),
      updated_window.render_cache.applied_change_sequence
    })

    windows = input.windows
    updated_windows = %{windows | map: Map.put(windows.map, window_id, updated_window)}
    %{input | windows: updated_windows}
  end

  defp targeted_probe_pipeline(parent) do
    fn input ->
      reset_windows =
        input.windows.map
        |> Enum.filter(fn {_id, window} -> window.render_cache.reset_pending end)
        |> Enum.map(&elem(&1, 0))
        |> Enum.sort()

      keyframe? =
        input.intent.frame.force_keyframe? or input.caches.last_acknowledged_frame_seq == 0

      base_frame_seq = if keyframe?, do: 0, else: input.caches.last_acknowledged_frame_seq

      send(parent, {
        :targeted_pipeline,
        input.frame_seq,
        input.caches.recovery_generation,
        base_frame_seq,
        keyframe?,
        reset_windows
      })

      windows =
        Map.new(input.windows.map, fn {id, window} ->
          {id, %{window | render_cache: %{window.render_cache | reset_pending: false}}}
        end)

      %{
        input
        | base_frame_seq: base_frame_seq,
          frame_admission: :accepted,
          windows: %{input.windows | map: windows},
          caches: %{
            input.caches
            | last_emitted_frame_seq: input.frame_seq,
              last_frame_keyframe?: keyframe?
          }
      }
    end
  end

  defp emit_commit_frame(input) do
    # The HeadlessPort fires :frame_ready on commit_frame (#2219), so a minimal
    # pipeline stub only needs to send a frame terminator.
    MingaEditor.Frontend.send_commands(input.intent.frame.port_manager, [
      MingaEditor.Frontend.Protocol.encode_commit_frame(input.frame_seq || 0)
    ])

    input
  end

  defp cache_probe_pipeline(parent) do
    fn input ->
      send(parent, {:pipeline_input, input.frame_seq, input.caches.last_emitted_frame_seq})
      %{input | caches: %{input.caches | last_emitted_frame_seq: input.frame_seq}}
    end
  end

  defp attach_line_fetch_handler(buffer) do
    handler_id = {__MODULE__, :line_fetch, make_ref()}
    parent = self()

    :ok =
      :telemetry.attach(
        handler_id,
        [:minga, :render, :line_fetch],
        fn
          _name, measurements, %{buffer: ^buffer} = metadata, _config ->
            send(parent, {:line_fetch, measurements, metadata})

          _name, _measurements, _metadata, _config ->
            :ok
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  defp attach_coalesce_handler(renderer) do
    handler_id = {__MODULE__, :coalesced, make_ref()}

    handler = fn name, measurements, metadata, parent ->
      if self() == renderer, do: send(parent, {:tel, name, measurements, metadata})
    end

    :ok = :telemetry.attach(handler_id, [:minga, :render, :coalesced], handler, self())
    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  defp park_in_flight(renderer) do
    Call.replace_state(renderer, fn state ->
      RendererState.schedule_frame(state, FrameAttempt.new(stub_intent(), 0, 0), make_ref())
    end)
  end

  defp elem_from_coalesce(state, attempt) do
    {:coalesced, coalesced, _dropped} = RendererState.coalesce_frame(state, attempt)
    coalesced
  end

  # The pipeline runs off the server, so the renderer goes idle when it handles the pipeline's result.
  defp await_idle(renderer) do
    HandledObserver.await(renderer, &(not RendererState.rendering?(&1)))
  end

  defp pending_lease_window_ids(renderer) do
    {:awaiting_ack, lease, _successor} = Call.state(renderer).frame_credit
    lease.output.caches.adapter_gui_caches.pending_window_delta_ids
  end

  defp connected_ack_pipeline(manager) do
    fn input ->
      generation = input.caches.recovery_generation
      frame_seq = input.frame_seq
      base_frame_seq = input.caches.last_acknowledged_frame_seq

      admission =
        Manager.send_render_commands(
          manager,
          connected_frame_commands(frame_seq, base_frame_seq, generation)
        )

      true = admission in [:accepted, :unwritable]

      %{
        input
        | frame_admission: admission,
          caches: %{
            input.caches
            | last_emitted_frame_seq: frame_seq,
              last_frame_keyframe?: base_frame_seq == 0
          }
      }
    end
  end

  defp start_readiness_manager(commander, extra_opts \\ []) do
    parent = self()
    manager = unique_process_name(:readiness_manager)

    opener = fn _spec, _opts ->
      endpoint = make_ref()
      send(parent, {:readiness_port, endpoint})
      endpoint
    end

    recording_commander = fn
      _port, <<0x63, epoch::32>>, _opts ->
        send(parent, {:wire_reset_probe, epoch})
        true

      port, batch, opts ->
        admitted? = commander.(port, batch, opts)
        if admitted?, do: send(parent, {:wire_batch, batch})
        admitted?
    end

    manager_pid =
      start_supervised!(
        {Manager,
         Keyword.merge(
           [
             name: manager,
             renderer_path: "/nonexistent",
             port_mode: :connected,
             conn_epoch: 1,
             port_opener: opener,
             port_commander: recording_commander,
             output_retry_ms: 60_000,
             output_failure_ms: 60_000
           ],
           extra_opts
         )},
        id: manager
      )

    assert_receive {:readiness_port, port}
    {manager, manager_pid, port}
  end

  defp terminal_readiness_editor do
    parent = self()
    reset_probe = Minga.Protocol.Opcodes.reset_probe()
    begin_frame = Minga.Protocol.Opcodes.begin_frame()

    commander = fn
      _port, <<^reset_probe, epoch::32>>, [:nosuspend] ->
        send(parent, {:wire_reset_probe, epoch})
        true

      _port, batch, [:nosuspend] ->
        send(parent, {:wire_batch, batch})
        true
    end

    {manager, manager_pid, port} =
      start_readiness_manager(commander,
        conn_epoch: 0,
        port_commander: commander,
        frame_ack_timeout_ms: 60_000
      )

    renderer =
      start_readiness_renderer(manager, ack_timeout_ms: 60_000, pipeline: &RenderPipeline.run/1)

    state = build_editor_state(:tui, renderer)

    editor = %{
      state
      | frontend: %{state.frontend | port_manager: manager},
        render: %{state.render | clock_ms: fn -> 60_000 end},
        session: MingaEditor.State.Session.complete_startup(state.session, state.session)
    }

    :ok = Manager.subscribe(manager)

    assert_receive {:wire_reset_probe, epoch}
    send(manager_pid, {port, {:data, ready_packet(80, 24, epoch)}})
    assert_receive {:minga_input, {:ready, 80, 24, 0, :new_connection}} = ready
    assert {:noreply, editor} = MingaEditor.handle_info(ready, editor)

    assert_receive {:wire_batch, <<^begin_frame, _::binary>> = first}
    assert {base, 0, generation} = frame_header(first)
    send(manager_pid, {port, {:data, <<0x0A, generation::32, base::32>>}})
    assert_receive {:minga_input, {:frame_applied, ^generation, ^base} = applied}
    assert {:noreply, ^editor} = MingaEditor.handle_info({:minga_input, applied}, editor)
    assert_receive {:render_done, %RenderReceipt{frame_seq: ^base}} = receipt
    assert {:noreply, editor} = MingaEditor.handle_info(receipt, editor)

    :ok =
      Minga.Buffer.Process.replace_content(editor.workspace.buffers.active, "rejected material")

    editor = MingaEditor.Renderer.render_or_async(editor)
    assert_receive {:wire_batch, <<^begin_frame, _::binary>> = rejected}
    assert {rejected_seq, ^base, ^generation} = frame_header(rejected)
    assert rejected =~ "rejected material"

    send(
      manager_pid,
      {port, {:data, <<0x0B, generation::32, rejected_seq::32, base::32, 15, 4>>}}
    )

    assert_receive {:minga_input,
                    {:frame_rejected, ^generation, ^rejected_seq, ^base, :resource_policy,
                     :terminal_frontend_failure}} =
                     rejected_event

    assert {:noreply, editor} = MingaEditor.handle_info(rejected_event, editor)

    assert %{frame_seq: ^rejected_seq, reason: :resource_policy} =
             rejection = RendererServer.terminal_failure(renderer)

    {manager, manager_pid, port, epoch, renderer, editor, rejection}
  end

  defp start_readiness_renderer(manager, opts) do
    parent = self()
    {id, server_opts} = Keyword.pop(opts, :id, RendererServer)

    start_supervised!(
      {RendererServer,
       Keyword.merge(
         [
           name: nil,
           editor_pid: parent,
           frontend_manager: manager,
           pipeline: readiness_pipeline(manager, parent),
           require_ack?: true
         ],
         server_opts
       )},
      id: id
    )
  end

  # Sends one frame transaction through the real Manager and records the
  # admission on the pipeline output exactly as the Emit stage does.
  defp readiness_pipeline(manager, parent) do
    fn input ->
      generation = input.caches.recovery_generation
      frame_seq = input.frame_seq

      base_frame_seq =
        if input.intent.frame.force_keyframe?,
          do: 0,
          else: input.caches.last_acknowledged_frame_seq

      admission =
        Manager.send_render_commands(
          manager,
          connected_frame_commands(frame_seq, base_frame_seq, generation)
        )

      keyframe? = base_frame_seq == 0
      send(parent, {:readiness_frame, frame_seq, admission, input.intent.revision, keyframe?})

      caches = %{
        input.caches
        | last_emitted_frame_seq: frame_seq,
          last_frame_keyframe?: keyframe?
      }

      Input.accept_emit_results(input, caches, input.font_registry, admission)
    end
  end

  defp revised_intent(revision), do: %{stub_intent() | revision: revision}

  defp connected_frame_commands(frame_seq, base_frame_seq, generation) do
    [
      Protocol.encode_begin_frame(frame_seq, base_frame_seq, generation),
      Protocol.encode_commit_frame(frame_seq)
    ]
  end

  defp frame_header(
         <<_opcode, frame_seq::32, base_frame_seq::32, generation::32, _rest::binary>>
       ),
       do: {frame_seq, base_frame_seq, generation}

  defp ready_packet(width, height, capabilities) when is_binary(capabilities) do
    version = Minga.Protocol.Opcodes.protocol_version()
    capability_version = if byte_size(capabilities) == 23, do: 3, else: 2

    <<0x03, width::16, height::16, capability_version, byte_size(capabilities),
      capabilities::binary, version::16, 0::8, 1::32>>
  end

  defp ready_packet(width, height, conn_epoch)
       when is_integer(conn_epoch) or is_nil(conn_epoch) do
    capabilities = <<0, 2, 1, 0, 0, 0, 1, 1, 64 * 1024 * 1024::32, 0::32, 0::32>>
    version = Minga.Protocol.Opcodes.protocol_version()

    case conn_epoch do
      nil ->
        <<0x03, width::16, height::16, 2, 20, capabilities::binary, version::16>>

      epoch ->
        <<0x03, width::16, height::16, 2, 20, capabilities::binary, version::16, 0::8, epoch::32>>
    end
  end

  defp unique_process_name(prefix),
    do: String.to_atom("#{prefix}_#{System.unique_integer([:positive])}")

  defp reject_base_sequence_mismatch(renderer, generation, frame_seq, last_applied) do
    RendererServer.frame_status(
      renderer,
      {:frame_rejected, generation, frame_seq, last_applied, :base_sequence_mismatch,
       :retryable_recovery}
    )
  end

  defp text_presentation do
    text = "hello"

    row = %Row{
      row_id: 101,
      row_type: :normal,
      buf_line: 4,
      text: text,
      spans: [],
      content_hash: Row.compute_hash(text, [])
    }

    visual =
      VisualRow.new(
        row,
        SourceOffsetMap.new(text, text, Decorations.new(), 4),
        0,
        byte_size(text),
        0
      )

    TextPresentation.new(
      1,
      self(),
      7,
      :server_test,
      {:windowed, {visual}},
      System.unique_integer([:positive, :monotonic])
    )
  end

  defp text_event(presentation) do
    TextEvent.new(%{
      window_id: presentation.window_id,
      presentation_id: presentation.presentation_id,
      row_index: 0,
      row_id: 101,
      utf16_offset: 1,
      button: :left,
      mods: 0,
      event_type: :press,
      click_count: 1,
      scroll_x: 0,
      scroll_y: 0
    })
  end

  defp stub_intent, do: stub_snapshot().intent

  defp intent_of(%Input{} = input), do: input.intent

  defp put_frame(%Input{} = input, frame) do
    %{input | intent: %{input.intent | frame: frame}}
  end

  defp stub_snapshot do
    intent = manual_intent()

    windows = %Windows{
      tree: intent.window_layout.tree,
      map: manual_render_windows(intent),
      active: intent.window_layout.active,
      next_id: intent.window_layout.next_id
    }

    Input.from_intent(intent, windows, %Caches{}, MingaEditor.UI.FontRegistry.new())
  end

  defp manual_intent do
    window = manual_window_intent()

    %Intent{
      frame: manual_frame_intent(),
      workspace: manual_workspace_intent(),
      windows: %{1 => window},
      window_layout: %{tree: MingaEditor.WindowTree.new(1), active: 1, next_id: 2},
      buffer_versions: %{},
      revision: 0
    }
  end

  defp manual_render_windows(%Intent{} = intent) do
    Map.new(intent.windows, fn {id, %WindowIntent{} = window} ->
      {id, Window.materialize(id, window, MingaEditor.Renderer.WindowCache.reset())}
    end)
  end

  defp manual_window_intent do
    %WindowIntent{
      accessibility_generation: 1,
      content: {:empty, :semantic},
      fills_editor: false,
      viewport: MingaEditor.Viewport.new(24, 80),
      cursor: {0, 0},
      fold_map: %MingaEditor.FoldMap{folds: []},
      fold_ranges: [],
      popup_meta: nil,
      scroll_velocity: %MingaEditor.Window.ScrollVelocity{},
      scroll_detach_cursor: nil,
      scroll_echo_anchor: nil,
      authoritative_scroll_seq: 0,
      horizontal_pan_ack: 0
    }
  end

  defp manual_workspace_intent do
    %WorkspaceIntent{
      buffers: %MingaEditor.State.Buffers{},
      file_tree: %MingaEditor.State.FileTree{},
      agent_ui: MingaEditor.Agent.UIState.new(),
      editing: MingaEditor.VimState.new(),
      document_highlights: nil,
      cmd_hover_link: nil,
      mouse: %MingaEditor.State.Mouse{},
      search: %MingaEditor.State.Search{},
      last_search_pattern: nil,
      last_search_options: [],
      keymap_scope: :editor,
      launchpad: nil,
      agent_transcript: nil,
      agent_transcript_lines: 0
    }
  end

  defp manual_frame_intent do
    shell_entry = ShellRuntime.default_entry()

    shell_runtime = ShellRuntime.new(shell_entry, %MingaEditor.Shell.Traditional.State{})
    extension_surfaces = MingaEditor.State.ExtensionSurfaces.new()

    %FrameIntent{
      port_manager: nil,
      theme: MingaEditor.UI.Theme.get!(MingaEditor.UI.Theme.default()),
      capabilities: %MingaEditor.Frontend.Capabilities{},
      shell_id: ShellRuntime.id(shell_runtime),
      shell: ShellRuntime.module(shell_runtime),
      shell_identity: ShellRuntime.identity(shell_runtime),
      shell_state: ShellRuntime.state(shell_runtime),
      notifications: [],
      sidebar_registry: extension_surfaces.sidebar_registry,
      extension_surfaces: extension_surfaces,
      extension_panels: [],
      extension_panel_binding: nil,
      face_override_registries: %{},
      editing_model: :vim,
      keymap_server: Minga.Keymap.Active,
      backend: :tui,
      layout: nil,
      focus_tree: nil,
      focus_owner: %Minga.RenderModel.UI.FocusOwner{
        responder: :editor_view,
        surface: :editor,
        window_id: 1
      },
      act_menu: :hidden,
      status_bar_data: nil,
      highlighting: %MingaEditor.State.Highlighting{},
      semantic_tokens: %{},
      semantic_token_revisions: %{},
      terminal_viewport: MingaEditor.Viewport.new(24, 80),
      last_input_seq: 0,
      force_keyframe?: false,
      line_spacing: 1.0,
      cursor_animate: nil,
      gui_config_state: nil,
      presentation_target: nil
    }
  end

  defp build_sync_shell_state(renderer_pid) do
    entry = %Entry{
      id: :fake,
      source: {:extension, :fake_shell},
      module: MingaEditor.Test.FakeShell,
      display_name: "Fake Shell",
      description: "Test shell",
      capabilities: [:tui],
      generation: 2
    }

    state = build_editor_state(:tui, renderer_pid)

    extension_surfaces =
      MingaEditor.State.ExtensionSurfaces.new(
        shell_registry_snapshot: Snapshot.from_entries([ShellRuntime.default_entry(), entry])
      )

    shell = ShellRuntime.new(entry, %{name: :fake, events: [], effect_probe: self()})
    %{state | extension_surfaces: extension_surfaces, shell_runtime: shell}
  end

  defp build_editor_state(backend, renderer_pid, content \\ "test") do
    events = unique_process_name(:renderer_editor_events)
    start_supervised!({Minga.Events, name: events}, id: events)

    diagnostics =
      start_supervised!({Diagnostics, name: nil, events_registry: events}, id: make_ref())

    options =
      start_supervised!({Minga.Config.Options, name: nil, events_registry: events},
        id: make_ref()
      )

    buf =
      start_supervised!(
        {Minga.Buffer, content: content, options_server: options, events_registry: events},
        id: make_ref()
      )

    workspace = %MingaEditor.Session.State{
      buffers: %MingaEditor.State.Buffers{
        active: buf,
        list: [buf],
        active_index: 0
      },
      editing: MingaEditor.VimState.new(),
      windows: %MingaEditor.State.Windows{
        tree: MingaEditor.WindowTree.new(1),
        map: %{1 => MingaEditor.Window.new(1, buf, 24, 80)},
        active: 1,
        next_id: 2
      },
      keymap_scope: :editor
    }

    port =
      start_supervised!(
        Supervisor.child_spec({Minga.Test.HeadlessPort, width: 80, height: 24}, id: make_ref())
      )

    %MingaEditor.State{
      frontend: %MingaEditor.State.Frontend{backend: backend, port_manager: port},
      workspace: workspace,
      interaction: MingaEditor.State.Interaction.new(options_server: options),
      render: %MingaEditor.State.Render{
        renderer: renderer_pid,
        diagnostics_store: diagnostics,
        read_auxiliary_version: fn _store -> nil end
      },
      lsp: MingaEditor.State.LSP.new(sync_server: self()),
      parser: MingaEditor.State.Parser.new(__MODULE__.Parser),
      shell_runtime:
        ShellRuntime.new(ShellRuntime.default_entry(), %MingaEditor.Shell.Traditional.State{})
    }
  end
end
