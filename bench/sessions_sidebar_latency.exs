defmodule Minga.Bench.SessionsSidebarLatency do
  @moduledoc """
  Measures Sessions Sidebar edits on an editor with 100 and 10,000 saved sessions,
  a live approval with 24 children, two reorderable tasks, and a 200-line source buffer.

      MIX_ENV=test mix run bench/sessions_sidebar_latency.exs 120

  Use the same script by absolute path from the archived clean baseline. The
  even argument is the warm sample count per scenario per pass, after 8 warmups.
  `MINGA_BENCH_CATALOGS=100` and `MINGA_BENCH_CASES=typing,filter` scope a run.
  Complete runs include a closed control, typing, filter, reorder and expansion;
  cold-open/reconnect/rollover and bounded delayed ack are separate observations.

  Latency measures queued input to committed headless GUI frame, not pixels.
  The work pass enables boundary telemetry and BEAM call profiling separately so
  walking the Submission for `external_size/1` does not pollute wall measurements.
  Request bytes are external term size, not heap copies. Allocation counts are
  traced words for the named functions, not a global allocator estimate.
  """

  Code.require_file("fixtures/sessions_sidebar.exs", __DIR__)

  alias Minga.Bench.SessionsSidebarFixture, as: Fixture
  alias Minga.Buffer.Process, as: Buffer
  alias Minga.Protocol.Opcodes
  alias Minga.Telemetry
  alias Minga.Test.{HeadlessPort, RecordingFrontend}
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.GenerationSupervisor
  alias MingaEditor.Renderer
  alias MingaEditor.Renderer.{Server, Submission}
  alias MingaEditor.RenderModel.UI.SessionsSidebarBuilder, as: Builder
  alias MingaEditor.RenderPipeline.Intent
  alias MingaEditor.Shell.Traditional.SessionsSidebarWorkflow, as: Workflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Frontend

  @caps %Capabilities{frontend_type: :native_gui, semantic_ui: true, float_support: :native}
  @warmups 8
  @timeout 30_000
  @burst 12
  @registry Module.concat(__MODULE__, Sidebars)
  @latency [:minga, :bench, :sessions_sidebar]
  @dispatch [:minga, :input, :dispatch]
  @boundary [:minga, :render, :boundary]
  @emit [:minga, :render, :emit_prepare, :stop]
  @wall_start @latency ++ [:start]
  @wall_stop @latency ++ [:stop]
  @input_start @dispatch ++ [:start]
  @begin_frame Opcodes.begin_frame()
  @commit_frame Opcodes.commit_frame()
  @warm ~w(typing_closed typing filter reorder expand)a
  @special ~w(lifecycle delayed_ack)a
  @probes [
    editor_capture: {:editor, {Renderer, :prepare_submission, 2}},
    editor_index: {:editor, {Builder, :index, 5}},
    renderer_projection: {:renderer, {Builder, :build_from_slice, 2}}
  ]

  @spec run(pos_integer()) :: :ok
  def run(samples) when samples > 0 and rem(samples, 2) == 0 do
    true = Mix.env() == :test
    cases = selected_cases()

    catalogs =
      System.get_env("MINGA_BENCH_CATALOGS", "100,10000")
      |> String.split(",")
      |> Enum.map(&String.to_integer/1)

    emit(%{
      catalogs: catalogs,
      live_tasks: 3,
      children: 24,
      viewport: [120, 40],
      warmups: @warmups,
      samples: samples,
      held_successors: @burst
    })

    Enum.each(catalogs, fn count ->
      Fixture.with_catalog(count, fn ->
        Enum.each(cases, fn scenario ->
          result = run_scenario(scenario, samples)
          emit(Map.merge(result, %{catalog: count, scenario: scenario}))
        end)
      end)
    end)
  end

  defp selected_cases do
    all = @warm ++ @special

    case System.get_env("MINGA_BENCH_CASES") do
      nil ->
        all

      raw ->
        Enum.map(String.split(raw, ","), fn name ->
          Enum.find(all, fn case_id -> Atom.to_string(case_id) == name end) ||
            raise "unknown scenario #{name}"
        end)
    end
  end

  defp run_scenario(:lifecycle, _samples), do: with_editor(:closed, &lifecycle/1)
  defp run_scenario(:delayed_ack, _samples), do: with_editor(:typing, &delayed_ack/1)

  defp run_scenario(scenario, samples) do
    latency = with_editor(scenario, &warm_pass(&1, samples, :latency))
    work = with_editor(scenario, &warm_pass(&1, samples, :work))
    Map.merge(work, latency)
  end

  defp with_editor(scenario, fun) do
    {width, height} = {120, 40}
    {:ok, port} = HeadlessPort.start_link(width: width, height: height, capabilities: @caps)
    {:ok, registry} = Sidebar.start_link(name: @registry, notify: false)

    {:ok, buffer} =
      Buffer.start_link(
        content: Enum.map_join(1..200, "\n", &"source line #{&1}"),
        filetype: :text
      )

    {:ok, generation} =
      GenerationSupervisor.start_editor_generation_link(
        name: __MODULE__,
        backend: :headless,
        port_manager: port,
        buffer: buffer,
        width: width,
        height: height,
        editing_model: :vim,
        sidebar_registry: @registry,
        suppress_tool_prompts: true
      )

    {:ok, editor} = GenerationSupervisor.editor_owner(generation)
    ref = HeadlessPort.prepare_await(port)
    send(editor, {:minga_input, {:ready, width, height, 0, :new_connection}})
    {:ok, _frame} = HeadlessPort.collect_frame(ref, @timeout)
    renderer = get(editor, & &1.render.renderer)
    bucket = begin_minute()
    fixture = Fixture.live(bucket)

    ctx = %{
      editor: editor,
      renderer: renderer,
      port: port,
      scenario: scenario,
      fixture: fixture,
      bucket: bucket
    }

    try do
      with_frame(ctx, 1, fn ->
        render_update(ctx, 1, fn state ->
          state = Fixture.seed(state, fixture)

          case scenario do
            closed when closed in [:typing_closed, :closed] -> state
            :typing -> state |> Fixture.open(fixture, scenario) |> Workflow.release()
            _open -> Fixture.open(state, fixture, scenario)
          end
        end)
      end)

      case scenario do
        typing when typing in [:typing, :typing_closed] ->
          with_frame(ctx, 2, fn -> key(ctx, ?i, 2) end)

        :filter ->
          with_frame(ctx, 2, fn -> key(ctx, ?/, 2) end)

        _ ->
          :ok
      end

      result = fun.(ctx)

      if bucket != current_bucket(),
        do: raise("clock crossed the minute bucket in #{scenario}; repeat this catalog/case")

      Map.put(result, :minute_bucket, bucket)
    after
      Supervisor.stop(generation)
      GenServer.stop(buffer)
      GenServer.stop(port)
      GenServer.stop(registry)
      Fixture.stop(fixture)
    end
  end

  defp warm_pass(ctx, samples, pass) do
    for n <- 1..(@warmups + 2) do
      seq = seq(n)
      with_frame(ctx, seq, fn -> dispatch(ctx, n, seq) end)
      if n <= 2, do: verify(ctx, n)
    end

    range = (@warmups + 3)..(@warmups + 2 + samples)

    result =
      case pass do
        :latency -> timed(ctx, range)
        :work -> work(ctx, range)
      end

    verify(ctx, Enum.max(range))
    result
  end

  defp seq(n), do: 100 + n
  defp key(ctx, cp, seq), do: send(ctx.editor, {:minga_input, {:key_press, cp, 0, seq}})

  defp dispatch(%{scenario: :reorder, fixture: fixture} = ctx, n, seq) do
    [first, second] = fixture.working
    pid = if rem(n, 2) == 1, do: second, else: first

    render_update(ctx, seq, fn state ->
      Telemetry.span(@dispatch, %{input_seq: seq}, fn ->
        before = state.agent_connection.tasks
        {:ok, entry} = Tasks.fetch(before, pid)
        status = if entry.status == :thinking, do: :tool_executing, else: :thinking

        next =
          Tasks.observe(before, pid, {:status_changed, status}, ctx.bucket * 60_000 - 500 + n)

        put_in(state.agent_connection.tasks, next) |> Workflow.on_tasks_changed(before)
      end)
    end)
  end

  defp dispatch(ctx, n, seq) do
    cp =
      case ctx.scenario do
        typing when typing in [:typing_closed, :typing] -> ?a
        :filter -> if rem(n, 2) == 1, do: ?q, else: 127
        :expand -> 9
      end

    key(ctx, cp, seq)
  end

  defp render_update(ctx, seq, update) do
    :sys.replace_state(
      ctx.editor,
      fn state ->
        state = update.(state)
        put_in(state.frontend, Frontend.correlate_input(state.frontend, seq)) |> Renderer.render()
      end,
      @timeout
    )
  end

  defp with_frame(ctx, seq, trigger) do
    ref = HeadlessPort.prepare_await(ctx.port, seq)
    trigger.()
    {:ok, %{input_seq: ^seq}} = HeadlessPort.collect_frame(ref, @timeout)
  end

  defp verify(ctx, n) do
    get(ctx.editor, fn state ->
      sidebar = Workflow.state(state)
      odd? = rem(n, 2) == 1

      case ctx.scenario do
        typing when typing in [:typing_closed, :typing] ->
          true = sidebar.visible? == (typing == :typing)
          false = sidebar.focused?
          content = Buffer.content(state.workspace.buffers.active)
          true = String.starts_with?(content, String.duplicate("a", n) <> "source line 1")

        :filter ->
          expected = if odd?, do: "q", else: ""
          ^expected = sidebar.query

          quartz? =
            Enum.any?(Workflow.entries(state), &(&1.title == "Quartz saved session saved-00002"))

          maple? =
            Enum.any?(Workflow.entries(state), &(&1.title == "Maple saved session saved-00001"))

          true = quartz?
          true = maple? != odd?

        :reorder ->
          [first, second] = ctx.fixture.working
          expected = if odd?, do: second, else: first
          %{pid: ^expected} = Enum.find(Workflow.entries(state), &(&1.pid in [first, second]))

        :expand ->
          ^odd? = MapSet.member?(sidebar.expanded_subagents, ctx.fixture.parent_key)
          children = Enum.count(Workflow.entries(state), &(&1.kind == :subagent))
          true = children == if(odd?, do: 24, else: 0)
      end

      if sidebar.visible?, do: true = sidebar.offer_minute_bucket == ctx.bucket
    end)
  end

  defp timed(ctx, range) do
    observe_events([@wall_start, @wall_stop, @input_start], ctx, fn ->
      {queue, wall} =
        Enum.map(range, fn n ->
          seq = seq(n)
          ref = HeadlessPort.prepare_await(ctx.port, seq)

          Telemetry.span(@latency, %{input_seq: seq}, fn ->
            dispatch(ctx, n, seq)
            {:ok, %{input_seq: ^seq}} = HeadlessPort.collect_frame(ref, @timeout)
          end)

          started = recv(:wall_start, seq)
          dispatched = recv(:input_start, seq)
          duration = recv(:wall_stop, seq)
          {microseconds(dispatched - started), microseconds(duration)}
        end)
        |> Enum.unzip()

      %{queue_us: summarize(queue), wall_us: summarize(wall), correlated: length(wall)}
    end)
  end

  defp work(ctx, range) do
    observe_events([@boundary, @emit], ctx, fn ->
      with_probes(ctx, fn ->
        rows =
          Enum.map(range, fn n ->
            seq = seq(n)
            with_frame(ctx, seq, fn -> dispatch(ctx, n, seq) end)
            {frame, bytes, false} = recv(:frame, seq)
            {recv(:request, frame), bytes, count_probe(:editor_capture, ctx, :time)}
          end)

        requests = Enum.map(rows, &elem(&1, 0))
        frames = Enum.map(rows, &elem(&1, 1))
        capture = Enum.map(rows, &elem(&1, 2))

        {_, _, capture_us} =
          Enum.reduce(capture, {0, 0, []}, fn {calls, us}, {prev_calls, prev_us, acc} ->
            true = calls == prev_calls + 1
            {calls, us, [us - prev_us | acc]}
          end)

        results =
          Map.new(@probes, fn {name, _} ->
            {calls, words} = count_probe(name, ctx, :memory)
            {^calls, us} = count_probe(name, ctx, :time)
            {name, %{calls: calls, total_us: us, allocated_words: words}}
          end)

        %{
          request_bytes: summarize(requests),
          frame_bytes: summarize(frames),
          capture_us: summarize(capture_us),
          work: results
        }
      end)
    end)
  end

  defp lifecycle(ctx) do
    observations =
      observe_events([@wall_start, @wall_stop, @boundary, @emit], ctx, fn ->
        old = (ctx.bucket - 1) * 60_000

        open =
          observed_frame(ctx, 10, fn ->
            render_update(ctx, 10, &Fixture.open(&1, ctx.fixture, :expand))
          end)

        reconnect =
          observed_frame(ctx, 11, fn ->
            :sys.replace_state(
              ctx.editor,
              fn state ->
                state = put_in(state.frontend, Frontend.correlate_input(state.frontend, 11))
                Renderer.frontend_ready(state, :new_connection)
              end,
              @timeout
            )
          end)

        true = reconnect.keyframe

        # Seed the actual renderer with last minute's offered rows, then let the
        # normal Editor capture rebind and project with its current sampled time.
        with_frame(ctx, 12, fn -> seed_previous_bucket(ctx, 12, old) end)
        {previous_frame, _bytes, _keyframe} = recv(:frame, 12)
        _ = recv(:request, previous_frame)
        "now" = approval_age(ctx.renderer)

        rollover = observed_frame(ctx, 13, fn -> render_update(ctx, 13, & &1) end)
        true = get(ctx.editor, &(Workflow.state(&1).offer_minute_bucket == ctx.bucket))
        "1m" = approval_age(ctx.renderer)

        %{
          cold_open: open,
          reconnect: reconnect,
          minute_rollover: rollover,
          approval_age: ["now", "1m"]
        }
      end)

    Map.merge(observations, %{activated: true, activation: verify_wire_activation(ctx)})
  end

  defp verify_wire_activation(%{port: port, editor: editor} = ctx) do
    input_seq = 14

    # Record the command boundaries received by the actual frontend, but only
    # for this untimed check. Ask it for a full resident snapshot.
    1 = :erlang.trace(port, true, [:receive])

    {frame_seq, commands} =
      try do
        with_frame(ctx, input_seq, fn ->
          :sys.replace_state(
            editor,
            fn state ->
              state = put_in(state.frontend, Frontend.correlate_input(state.frontend, input_seq))
              Renderer.frontend_ready(state, :new_connection)
            end,
            @timeout
          )
        end)

        committed_commands(port, input_seq)
      after
        1 = :erlang.trace(port, false, [:receive])
        drain_frontend_trace(port, :erlang.trace_delivered(port))
      end

    activation = Fixture.verify_activation(editor, commands, Builder.instance_id(), @timeout)
    Map.merge(activation, %{input_seq: input_seq, frame_seq: frame_seq})
  end

  defp committed_commands(port, input_seq) do
    receive do
      {:trace, ^port, :receive,
       {:"$gen_call", _from,
        {:send_render_commands,
         [<<@begin_frame, frame_seq::32, 0::32, _generation::32>> | _] = commands, _sent_at}}} ->
        case List.last(commands) do
          <<@commit_frame, ^frame_seq::32, ^input_seq::32>> -> {frame_seq, commands}
          _other_frame -> committed_commands(port, input_seq)
        end
    after
      @timeout -> raise "missing recorded keyframe for input #{input_seq}"
    end
  end

  defp drain_frontend_trace(port, ref) do
    receive do
      {:trace, ^port, :receive, _message} -> drain_frontend_trace(port, ref)
      {:trace_delivered, ^port, ^ref} -> :ok
    after
      @timeout -> raise "frontend trace did not finish"
    end
  end

  defp seed_previous_bucket(ctx, seq, old) do
    :sys.replace_state(
      ctx.editor,
      fn state ->
        state = put_in(state.frontend, Frontend.correlate_input(state.frontend, seq))
        previous = Workflow.rebind_if_catalog_stale(state, now: old)
        {previous, revision} = EditorState.submit_render_intent(previous)
        submission = previous |> Intent.from_editor_state(revision, old) |> Submission.full()
        {:ok, _receipt} = Server.render_sync(ctx.renderer, submission, 0)
        previous
      end,
      @timeout
    )
  end

  defp approval_age(renderer) do
    renderer
    |> sidebar_model()
    |> Map.fetch!(:rows)
    |> Enum.find(&(&1.title == "Review live approval"))
    |> Map.fetch!(:meta)
  end

  defp sidebar_model(renderer) do
    key = {:extension_sidebar, Builder.instance_id()}
    {_dep_key, model} = get(renderer, &Map.fetch!(&1.surface_cache.entries, key))
    model
  end

  defp observed_frame(ctx, seq, trigger) do
    ref = HeadlessPort.prepare_await(ctx.port, seq)

    Telemetry.span(@latency, %{input_seq: seq}, fn ->
      trigger.()
      {:ok, %{input_seq: ^seq}} = HeadlessPort.collect_frame(ref, @timeout)
    end)

    _ = recv(:wall_start, seq)
    time = recv(:wall_stop, seq)
    {frame, bytes, keyframe} = recv(:frame, seq)

    %{
      wall_us_with_boundary_probe: microseconds(time),
      request_bytes: recv(:request, frame),
      frame_bytes: bytes,
      keyframe: keyframe
    }
  end

  defp delayed_ack(ctx) do
    {:ok, port} = RecordingFrontend.start_link(owner: self(), capabilities: @caps)
    generation = :atomics.new(1, [])

    {:ok, server} =
      Server.start_link(
        name: nil,
        editor_pid: self(),
        ack_timeout_ms: @timeout,
        recovery_reserver: fn -> {:atomics.add_get(generation, 1, 1), 1} end
      )

    try do
      state = :sys.get_state(ctx.editor, @timeout)
      native = %{state | frontend: %{state.frontend | backend: :gui, port_manager: port}}
      submission = native |> Intent.from_editor_state(1, ctx.bucket * 60_000) |> Submission.full()
      :ok = Server.cast_snapshot(server, submission, 1)
      {1, 0, 1} = written(port)
      ack(server, 1, 1)
      idle = retained(server)

      :ok = Server.cast_snapshot(server, submission, 2)
      {2, 1, 1} = written(port)
      last = @burst + 2
      Enum.each(3..last, &Server.cast_snapshot(server, submission, &1))

      true =
        get(server, fn state ->
          match?({:awaiting_ack, %{attempt: %{seq: 2}}, %{seq: ^last}}, state.frame_credit)
        end)

      held = retained(server)
      ack(server, 1, 2)
      {^last, 2, 1} = written(port)
      ack(server, 1, last)
      false = Server.rendering?(server)

      %{
        burst: @burst,
        idle_bytes: idle,
        held_bytes: held,
        drained_bytes: retained(server),
        held_frames: 1,
        coalesced_successors: 1
      }
    after
      GenServer.stop(server)
      GenServer.stop(port)
    end
  end

  defp retained(pid) do
    true = :erlang.garbage_collect(pid)
    {:memory, bytes} = Process.info(pid, :memory)
    bytes
  end

  defp written(port) do
    receive do
      {:frontend_commands, ^port,
       [<<@begin_frame, seq::32, base::32, generation::32, _::binary>> | _]} ->
        {seq, base, generation}
    after
      @timeout -> raise "renderer did not write the expected acknowledged frame"
    end
  end

  defp ack(server, generation, frame) do
    :ok = Server.frame_status(server, {:frame_applied, generation, frame})

    receive do
      {:render_done, %{frame_seq: ^frame}} -> :ok
    after
      @timeout -> raise "renderer did not drain frame #{frame}"
    end
  end

  defp with_probes(ctx, fun) do
    for {_name, {_owner, {module, _, _} = mfa}} <- @probes do
      Code.ensure_loaded!(module)
      1 = :erlang.trace_pattern(mfa, true, [:call_time, :call_memory])
    end

    for pid <- [ctx.editor, ctx.renderer], do: 1 = :erlang.trace(pid, true, [:call])

    try do
      fun.()
    after
      for pid <- [ctx.editor, ctx.renderer], do: :erlang.trace(pid, false, [:call])

      for {_name, {_owner, mfa}} <- @probes,
          do: :erlang.trace_pattern(mfa, false, [:call_time, :call_memory])
    end
  end

  defp count_probe(name, ctx, kind) do
    {owner, mfa} = Keyword.fetch!(@probes, name)
    pid = Map.fetch!(ctx, owner)
    flag = if kind == :time, do: :call_time, else: :call_memory
    {^flag, facts} = :erlang.trace_info(mfa, flag)

    case List.keyfind(facts, pid, 0) do
      {^pid, calls, seconds, us} -> {calls, seconds * 1_000_000 + us}
      {^pid, calls, words} -> {calls, words}
      nil -> {0, 0}
    end
  end

  defp observe_events(events, ctx, fun) do
    handler = make_ref()

    :ok =
      :telemetry.attach_many(
        handler,
        events,
        &__MODULE__.observe/4,
        {self(), ctx.editor, ctx.renderer}
      )

    try do
      fun.()
    after
      :telemetry.detach(handler)
    end
  end

  @doc false
  @spec observe([atom()], map(), map(), {pid(), pid(), pid()}) :: :ok
  def observe(@wall_start, %{monotonic_time: t}, %{input_seq: seq}, {driver, _, _})
      when self() == driver do
    send(driver, {:wall_start, seq, t})
    :ok
  end

  def observe(@wall_stop, %{duration: duration}, %{input_seq: seq}, {driver, _, _})
      when self() == driver do
    send(driver, {:wall_stop, seq, duration})
    :ok
  end

  def observe(@input_start, %{monotonic_time: t}, %{input_seq: seq}, {driver, editor, _})
      when self() == editor do
    send(driver, {:input_start, seq, t})
    :ok
  end

  def observe(@boundary, %{request_bytes: bytes}, %{frame_seq: frame}, {driver, _, renderer})
      when self() == renderer do
    send(driver, {:request, frame, bytes})
    :ok
  end

  def observe(
        @emit,
        _,
        %{input_seq: seq, frame_seq: frame, byte_count: bytes, keyframe?: keyframe},
        {driver, _, renderer}
      )
      when self() == renderer do
    send(driver, {:frame, seq, {frame, bytes, keyframe}})
    :ok
  end

  def observe(_, _, _, _), do: :ok

  defp recv(event, seq) do
    receive do
      {^event, ^seq, value} -> value
    after
      @timeout -> raise "missing #{event} observation for sequence #{seq}"
    end
  end

  defp get(pid, fun), do: fun.(:sys.get_state(pid, @timeout))

  # The Editor samples wall time in its real capture path. Start each pass
  # near the beginning of a minute rather than substitute a production clock.
  defp begin_minute do
    now = System.os_time(:millisecond)
    elapsed = rem(now, 60_000)

    if elapsed > 30_000 do
      Process.sleep(60_000 - elapsed + 1)
      current_bucket()
    else
      div(now, 60_000)
    end
  end

  defp current_bucket, do: div(System.os_time(:millisecond), 60_000)
  defp microseconds(duration), do: System.convert_time_unit(duration, :native, :microsecond)
  defp emit(result), do: IO.puts(JSON.encode!(result))

  defp summarize(values) do
    sorted = Enum.sort(values)
    n = length(sorted)

    %{
      samples: n,
      p50: Enum.at(sorted, div(n + 1, 2) - 1),
      p99: Enum.at(sorted, div(n * 99 + 99, 100) - 1),
      min: hd(sorted),
      max: List.last(sorted)
    }
  end
end

samples =
  case System.argv() do
    [] -> 120
    [n] -> String.to_integer(n)
  end

Minga.Bench.SessionsSidebarLatency.run(samples)
