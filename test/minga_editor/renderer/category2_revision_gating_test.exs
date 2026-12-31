defmodule MingaEditor.Renderer.Category2RevisionGatingTest do
  use ExUnit.Case, async: true

  alias Minga.Frontend.Adapter.GUI.{
    Caches,
    EmptyStateEncoder,
    FileTreeEncoder,
    PickerEncoder,
    StructuredListEncoder,
    TasksDrawerEncoder
  }

  alias Minga.Protocol.Opcodes
  alias Minga.RenderModel.UI.{EmptyState, FileTree, Picker, StructuredList, TasksDrawer}
  alias Minga.RenderModel.UI.StructuredList.{Control, Row}
  alias Minga.Test.Call
  alias Minga.Test.RecordingFrontend
  alias MingaAgent.SessionCatalog
  alias MingaEditor.RenderModel.UI.SessionsSidebarBuilder
  alias MingaEditor.RenderPipeline.{FrameIntent, Input, Intent}

  alias MingaEditor.Renderer.{
    AckLease,
    FrameAttempt,
    FrameHandler,
    Server,
    StaleIntentError,
    State,
    Submission,
    SurfaceCache
  }

  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Shell.Traditional.SessionsSidebarWorkflow
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.{BufferLifecycle, SessionsSidebar}
  alias MingaEditor.StatusBar.Data, as: StatusBarData

  @op_begin_frame Opcodes.begin_frame()
  @op_status Opcodes.gui_status_bar()
  @op_gui_file_tree Opcodes.gui_file_tree()
  @op_gui_structured_list Opcodes.gui_structured_list()

  defp decode_structured_list(cmd) do
    <<@op_gui_structured_list, len::32, payload::binary-size(len)>> = cmd
    payload
  end

  defp replace_rows_byte(
         <<_sid::8, _inst::64, _place::8, _offer::64, _foc::8, _flags::8, _status::8, sl::16,
           _::binary-size(sl), _hp::8, _sel::64, _cur::64, _mark::64, _anc::64, _rg::32, _ss::32,
           tl::16, _::binary-size(tl), subl::16, _::binary-size(subl), fl::16, _::binary-size(fl),
           0::8, 0::8, _bid::64, _bt::8, bl::16, _::binary-size(bl), bal::8, _::binary-size(bal),
           ball::16, _::binary-size(ball), eg::8, _::binary-size(eg), et::16, _::binary-size(et),
           ew::16, _::binary-size(ew), _es::8, _ea::8, replace_rows::8, _::binary>>
       ),
       do: replace_rows

  describe "acknowledged status-bar delivery" do
    for {fault, retry_base, generation} <- [
          {:frame_rejected, 0, 2},
          {:window_ref_miss, 10, 1},
          {:timeout, 0, 2}
        ] do
      test "an unapplied status change is resent after #{fault}" do
        {renderer, frontend, editor} = status_client(:target)
        original = status_submission(editor, 1)
        assert :ok = Server.cast_snapshot(renderer, original, 10)
        assert {{10, 0, 1}, [initial]} = status_frame(frontend)
        status_ack(renderer, 1, 10)

        :ok = Minga.Buffer.move_to(editor.workspace.buffers.active, {1, 0})
        changed = status_submission(editor, 2)
        assert :ok = Server.cast_snapshot(renderer, changed, 11)
        assert {{11, 10, 1}, [delta]} = status_frame(frontend)
        refute delta == initial

        Server.frame_status(renderer, {:frame_applied, 2, 11})
        Server.frame_status(renderer, {:frame_applied, 1, 10})
        assert Server.acknowledgement_state(renderer) == {1, 10}
        refute_received {:render_done, %{frame_seq: 11}}

        case unquote(fault) do
          :frame_rejected ->
            Server.frame_status(
              renderer,
              {:frame_rejected, 1, 11, 10, :base_sequence_mismatch, :retryable_recovery}
            )

          :window_ref_miss ->
            Server.frame_status(renderer, {:window_ref_miss, 1, 11, 10, 1})

          :timeout ->
            send(renderer, {:frame_ack_timeout, 1, 11})
        end

        assert {{retry, unquote(retry_base), unquote(generation)}, [^delta]} =
                 status_frame(frontend)

        refute retry == 11
        status_ack(renderer, unquote(generation), retry)
        next = retry + 1
        assert :ok = Server.cast_snapshot(renderer, changed, next)
        assert {{^next, ^retry, unquote(generation)}, []} = status_frame(frontend)
      end
    end

    test "both ready resets resend the modeline and leave a sibling client on its own delta base" do
      {renderer, frontend, editor} = status_client(:target)
      {sibling, sibling_port, sibling_editor} = status_client(:sibling)
      original = status_submission(editor, 1)
      sibling_original = status_submission(sibling_editor, 1)

      assert :ok = Server.cast_snapshot(renderer, original, 10)
      assert {{10, 0, 1}, [status]} = status_frame(frontend)
      status_ack(renderer, 1, 10)

      assert :ok = Server.cast_snapshot(sibling, sibling_original, 10)
      assert {{10, 0, 1}, [_]} = status_frame(sibling_port)
      status_ack(sibling, 1, 10)

      # The validated File Tree projection belongs to the renderer, not to the
      # connection. Independent ready transitions must preserve that cache.
      cache_before = Call.state(renderer).surface_cache
      assert %{file_tree: {_key, %FileTree{}}} = cache_before.entries

      for {origin, seq, generation} <- [{:in_place_reset, 11, 2}, {:new_connection, 12, 3}] do
        assert :ok = Server.cast_recovery(renderer, origin, original, seq)
        assert {{^seq, 0, ^generation}, [^status]} = status_frame(frontend)
        assert Call.state(renderer).surface_cache == cache_before
        status_ack(renderer, generation, seq)

        assert :ok = Server.cast_snapshot(sibling, sibling_original, seq)
        assert {{^seq, base, 1}, []} = status_frame(sibling_port)
        assert base == seq - 1
        status_ack(sibling, 1, seq)
      end
    end
  end

  defp status_client(id) do
    frontend = start_supervised!({RecordingFrontend, owner: self()}, id: {:frontend, id})
    generation = :atomics.new(1, [])

    renderer =
      start_supervised!(
        {Server,
         name: nil,
         editor_pid: self(),
         ack_timeout_ms: Application.fetch_env!(:ex_unit, :assert_receive_timeout),
         recovery_reserver: fn -> {:atomics.add_get(generation, 1, 1), 1} end},
        id: {:renderer, id}
      )

    {renderer, frontend, TestHelpers.gui_state(backend: :gui, port_manager: frontend)}
  end

  defp status_submission(editor, revision),
    do: editor |> Intent.from_editor_state(revision) |> Submission.full()

  defp status_frame(frontend) do
    assert_receive {:frontend_commands, ^frontend,
                    [<<@op_begin_frame, seq::32, base::32, generation::32, _::binary>> | _] = cmds}

    {{seq, base, generation}, Enum.filter(cmds, &match?(<<@op_status, _::binary>>, &1))}
  end

  defp status_ack(renderer, generation, seq) do
    Server.frame_status(renderer, {:frame_applied, generation, seq})
    assert_receive {:render_done, %{frame_seq: ^seq}}
  end

  describe "two-cache separation and SurfaceCache memoization" do
    test "SurfaceCache hits on identical dep_key and evicts closed surfaces" do
      cache = SurfaceCache.new()
      dep_key = {:sessions_sidebar, true, true, 7, {1, 1}, 100}

      model = %StructuredList{
        surface_id: :extension_sidebar,
        instance_id: 1,
        offer: 7,
        dep_key: dep_key
      }

      assert :miss = SurfaceCache.fetch(cache, {:extension_sidebar, 1}, dep_key)
      cache = SurfaceCache.put(cache, {:extension_sidebar, 1}, dep_key, model)
      assert {:ok, ^model} = SurfaceCache.fetch(cache, {:extension_sidebar, 1}, dep_key)

      evicted = SurfaceCache.evict(cache, {:extension_sidebar, 1})
      assert :miss = SurfaceCache.fetch(evicted, {:extension_sidebar, 1}, dep_key)
    end

    test "UI.Builder reuses memoized SessionsSidebar across repeated buffer keystrokes with zero rebuilds" do
      state = TestHelpers.base_state(port_manager: nil)

      saved = [
        %{
          id: "sess-1",
          title: "First",
          project_path: "/tmp/proj",
          last_message_at: 1_700_000_000_000,
          turn_count: 2
        }
      ]

      state =
        SessionsSidebarWorkflow.open(state,
          saved_sessions: saved,
          now: 1_700_000_000_000
        )

      input = Input.from_editor_state(state)
      ctx = MingaEditor.Frontend.Emit.Context.from_input(input)
      slice = ctx.intent.frame.sessions_sidebar_slice
      assert %{visible?: true} = slice

      {ui1, cache1} = MingaEditor.RenderModel.UI.Builder.build_ui_cached(ctx, nil, nil)
      assert map_size(cache1.entries) > 0

      # Second frame with identical slice (simulating typing into an active buffer or chat) hits SurfaceCache.
      ctx2 = %{ctx | surface_cache: cache1}
      {ui2, cache2} = MingaEditor.RenderModel.UI.Builder.build_ui_cached(ctx2, nil, nil)

      assert cache2 == cache1
      sid = SessionsSidebarBuilder.instance_id()
      s1 = Enum.find(ui1.structured_lists, &(&1.instance_id == sid))
      s2 = Enum.find(ui2.structured_lists, &(&1.instance_id == sid))
      assert s1 != nil
      assert s1 === s2
    end

    @tag :tmp_dir
    test "the cached Sessions sidebar updates a live session's age without reordering rows", %{
      tmp_dir: dir
    } do
      now = 100 * 60_000
      session = self()

      # A cache miss reads the catalog by config directory, independently of the workflow's saved sessions.
      opts = [config_dir: dir, saved_sessions: [], remote_sessions: [], now: now]

      state =
        TestHelpers.base_state(port_manager: nil)
        |> EditorState.follow_agent_task(session, now, session_id: "existing", title: "Existing")
        |> EditorState.observe_agent_task_event(
          session,
          {:transcript_activity, "existing", now - 15 * 60_000},
          now
        )
        |> SessionsSidebarWorkflow.open(opts)

      context =
        state |> Input.from_editor_state() |> MingaEditor.Frontend.Emit.Context.from_input()

      {before, cache} = MingaEditor.RenderModel.UI.Builder.build_ui_cached(context, nil, nil)
      on_sidebar = &(&1.instance_id == SessionsSidebarBuilder.instance_id())
      before_sidebar = Enum.find(before.structured_lists, on_sidebar)

      assert %{meta: "15m", id: row_id} =
               Enum.find(before_sidebar.rows, &(&1.title == "Existing"))

      sidebar = TraditionalState.sessions_sidebar(state.shell_runtime.state)
      assert Map.fetch!(sidebar.offered_rows, row_id) == "session:existing"

      updated =
        state
        |> EditorState.observe_agent_task_event(
          session,
          {:transcript_activity, "existing", now},
          now
        )
        |> SessionsSidebarWorkflow.on_tasks_changed(state.agent_connection.tasks, opts)

      context =
        updated |> Input.from_editor_state() |> MingaEditor.Frontend.Emit.Context.from_input()

      {after_update, _cache} =
        MingaEditor.RenderModel.UI.Builder.build_ui_cached(
          %{context | surface_cache: cache},
          nil,
          nil
        )

      after_sidebar = Enum.find(after_update.structured_lists, on_sidebar)
      assert after_sidebar.offer == before_sidebar.offer

      assert %{meta: "now", id: ^row_id} =
               Enum.find(after_sidebar.rows, &(&1.title == "Existing"))
    end

    test "Adapter.GUI.Caches uses dep_key baselines and drops legacy last_*_fp fields" do
      caches = Caches.new()
      refute Map.has_key?(caches, :last_file_tree_fp)
      refute Map.has_key?(caches, :last_picker_fp)
      refute Map.has_key?(caches, :last_empty_state_fp)
      refute Map.has_key?(caches, :last_tasks_drawer_fp)

      ft = %FileTree{root_path: "/tmp/proj", status: :ready, dep_key: {:ready, :s1, :sel1}}
      {cmd1, caches} = FileTreeEncoder.encode(ft, caches)
      assert is_binary(cmd1)
      assert {nil, ^caches} = FileTreeEncoder.encode(ft, caches)

      picker = %Picker{visible?: true, title: "Find", dep_key: {:open, :p1, 1, :none}}
      {pcmd1, caches} = PickerEncoder.encode(picker, caches)
      assert is_binary(pcmd1)
      assert {nil, ^caches} = PickerEncoder.encode(picker, caches)

      home = %EmptyState{visible?: true, title: "proj", dep_key: {:visible, 1}}
      {hcmd1, caches} = EmptyStateEncoder.encode(home, caches)
      assert is_binary(hcmd1)
      assert {nil, ^caches} = EmptyStateEncoder.encode(home, caches)

      tasks = %TasksDrawer{visible?: true, title: "Agents", dep_key: {:tasks, 1}}
      {tcmd1, caches} = TasksDrawerEncoder.encode(tasks, caches)
      assert is_binary(tcmd1)
      assert {nil, ^caches} = TasksDrawerEncoder.encode(tasks, caches)
    end

    test "reset_after_ready preserves surface_cache; :in_place_reset keeps terminal rejection; :new_connection clears it" do
      state = State.new(require_ack?: true, recovery_reserver: fn -> {1, 1} end)
      intent = TestHelpers.base_state(port_manager: nil) |> Intent.from_editor_state(1)
      cache_key = {:extension_sidebar, 99}
      surface_cache = SurfaceCache.put(state.surface_cache, cache_key, :dep1, :built_model)

      attempt = FrameAttempt.new(intent, 1, 0)
      output = TestHelpers.base_state(port_manager: nil) |> Input.from_editor_state()
      lease = AckLease.start_unadmitted(attempt, output)

      state = %{state | surface_cache: surface_cache, frame_credit: {:awaiting_ack, lease, nil}}
      {:idle, rejected} = State.terminal_failure(state, 0, :resource_policy)
      assert rejected.rejection_state.terminal != nil

      in_place = State.reset_after_ready(rejected, 2, :in_place_reset)
      assert in_place.rejection_state.terminal != nil
      assert in_place.caches.adapter_gui_caches == Caches.new()
      assert {:ok, :built_model} = SurfaceCache.fetch(in_place.surface_cache, cache_key, :dep1)

      fresh = State.reset_after_ready(rejected, 3, :new_connection)
      assert fresh.rejection_state.terminal == nil
      assert fresh.caches.adapter_gui_caches == Caches.new()
      assert {:ok, :built_model} = SurfaceCache.fetch(fresh.surface_cache, cache_key, :dep1)
    end

    test "AckLease rollback on window_ref_miss keeps prior Adapter.GUI.Caches dep_key baseline" do
      state = State.new(require_ack?: true, recovery_reserver: fn -> {1, 1} end)
      prior_adapter = %{Caches.new() | last_empty_state_dep_key: {:visible, 1}}

      prior_caches = %{
        state.caches
        | adapter_gui_caches: prior_adapter,
          last_acknowledged_frame_seq: 1
      }

      speculative_adapter = %{prior_adapter | last_empty_state_dep_key: {:visible, 2}}
      speculative_caches = %{prior_caches | adapter_gui_caches: speculative_adapter}

      intent = TestHelpers.base_state(port_manager: nil) |> Intent.from_editor_state(2)

      output = %{
        Input.from_editor_state(TestHelpers.base_state(port_manager: nil))
        | caches: speculative_caches
      }

      lease = AckLease.start_unadmitted(FrameAttempt.new(intent, 2, 0), output)

      state = %{state | caches: prior_caches, frame_credit: {:awaiting_ack, lease, nil}}

      {:noreply, after_miss} =
        MingaEditor.Renderer.AckHandler.handle(state, {:window_ref_miss, 1, 2, 1, 1})

      assert after_miss.caches.adapter_gui_caches.last_empty_state_dep_key == {:visible, 1}
    end

    test "stale ETS cache-miss defers without poisoning SurfaceCache and sends refresh request" do
      dir =
        Path.join(
          System.tmp_dir!(),
          "minga-stale-intent-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)

      cat_table = :"session_cat_test_#{System.unique_integer([:positive])}"
      cat_name = :"session_cat_srv_#{System.unique_integer([:positive])}"
      events_name = :"session_cat_events_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :duplicate, name: events_name})

      start_supervised!(
        {SessionCatalog,
         name: cat_name,
         table: cat_table,
         events_registry: events_name,
         default_dirs: [],
         read_entry: fn _path, _mtime -> {nil, nil} end}
      )

      SessionCatalog.reconcile(dir, server: cat_name, table: cat_table)
      {epoch, rev} = SessionCatalog.version(dir, table: cat_table)
      stale_ver = {epoch, rev + 10}

      slice = %{
        visible?: true,
        sidebar: %SessionsSidebar{
          visible?: true,
          focused?: true,
          offer: 5,
          catalog_version: stale_ver
        },
        focused?: true,
        project_root: dir,
        last_conversation: nil,
        tasks: %MingaEditor.Agent.Tasks{},
        conversations: %{},
        minute_bucket: 100,
        catalog_version: stale_ver,
        dep_key: {:sessions_sidebar, 5, stale_ver}
      }

      assert_raise StaleIntentError, fn ->
        SessionsSidebarBuilder.build_from_slice(slice, config_dir: dir, table: cat_table)
      end

      pipeline = fn _input ->
        raise StaleIntentError,
          surface: :sessions_sidebar,
          intent_version: stale_ver,
          ets_version: {epoch, rev}
      end

      state =
        State.new(
          editor_pid: self(),
          pipeline: pipeline,
          require_ack?: false,
          recovery_reserver: fn -> {1, 1} end
        )

      intent = TestHelpers.base_state(port_manager: nil) |> Intent.from_editor_state(1)
      attempt = FrameAttempt.new(intent, 1, 0)
      {:noreply, after_defer} = FrameHandler.run(state, attempt, 0)

      assert_receive {:renderer_refresh_intent, _renderer}
      assert after_defer.surface_cache == state.surface_cache
      assert after_defer.caches == state.caches
    end

    test "synchronous render_buffer/1 rebinds stale SessionsSidebar catalog version and retries" do
      {:ok, counter} = Agent.start_link(fn -> 0 end)
      on_exit(fn -> if Process.alive?(counter), do: Agent.stop(counter) end)

      pipeline = fn input ->
        case Agent.get_and_update(counter, fn n -> {n, n + 1} end) do
          0 ->
            raise StaleIntentError,
              surface: :sessions_sidebar,
              intent_version: {1, 1},
              ets_version: {1, 2}

          _ ->
            input
        end
      end

      {:ok, renderer} =
        start_supervised(
          {MingaEditor.Renderer.Server,
           name: nil, editor_pid: nil, pipeline: pipeline, require_ack?: false}
        )

      reader = MingaEditor.Renderer.Server.text_interaction_reader(renderer)
      state = TestHelpers.base_state(port_manager: nil)

      state = %{
        state
        | render: MingaEditor.State.Render.connect_renderer(state.render, renderer, reader)
      }

      state = SessionsSidebarWorkflow.open(state, saved_sessions: [], now: 5_000)

      _rendered = MingaEditor.Renderer.render_buffer(state)
      assert Agent.get(counter, & &1) == 2
    end
  end

  describe "keyframes, delta tombstones, and append contracts" do
    test "keyframe emits open zero-row Install Output with replace_rows = 1 and hidden FileTree with projectRoot" do
      install_empty = %StructuredList{
        surface_id: :install_output,
        offer: 4,
        focused?: true,
        flags: 0x2A,
        status: :waiting,
        status_label: "Waiting",
        title: "demo",
        footer_caption: "install output",
        first_retained_id: 1,
        rows: {:install_output, %{first_id: 1, count: 0, lines: :queue.new()}}
      }

      {[cmd], _caches} = StructuredListEncoder.encode([install_empty], Caches.new())
      payload = decode_structured_list(cmd)
      assert <<3, 0::64, 0, 4::64, _rest::binary>> = payload
      assert replace_rows_byte(payload) == 1

      hidden_tree = %FileTree{root_path: "/project/root", status: :hidden}
      {ft_cmd, _caches} = FileTreeEncoder.encode(hidden_tree, Caches.new())
      assert <<@op_gui_file_tree, _len::32, 4::8, flags::8, 0::8, _rest::binary>> = ft_cmd
      assert Bitwise.band(flags, 0x01) == 0
      assert ft_cmd =~ "/project/root"
    end

    test "delta hide tombstone emitted once for closed ExtensionSidebar instance" do
      id_a = StructuredList.extension_sidebar_instance_id("ext_a")
      id_b = StructuredList.extension_sidebar_instance_id("ext_b")

      ext_a = %StructuredList{
        surface_id: :extension_sidebar,
        instance_id: id_a,
        placement: :sidebar,
        offer: 10,
        title: "A",
        rows: [%Row{id: 1, title: "a"}]
      }

      ext_b = %StructuredList{
        surface_id: :extension_sidebar,
        instance_id: id_b,
        placement: :sidebar,
        offer: 20,
        title: "B",
        rows: [%Row{id: 1, title: "b"}]
      }

      {[_cmd_a, _cmd_b], caches} = StructuredListEncoder.encode([ext_a, ext_b], Caches.new())
      {[hide_a], caches_after_hide} = StructuredListEncoder.encode([ext_b], caches)
      assert <<7, ^id_a::64, 1, 0::64, _rest::binary>> = decode_structured_list(hide_a)

      assert {nil, ^caches_after_hide} = StructuredListEncoder.encode([ext_b], caches_after_hide)
    end

    test "Install Output emits replace_rows = 2 on prune-only advance and replace_rows = 1 on prune overrun" do
      model = fn first_id, lines ->
        %StructuredList{
          surface_id: :install_output,
          offer: 7,
          focused?: true,
          flags: 0x2A,
          status: :working,
          status_label: "Compiling",
          title: "pkg",
          footer_caption: "install output",
          first_retained_id: first_id,
          rows:
            {:install_output,
             %{first_id: first_id, count: length(lines), lines: :queue.from_list(lines)}}
        }
      end

      {[c1], caches} = StructuredListEncoder.encode([model.(1, ["a", "b", "c"])], Caches.new())
      assert replace_rows_byte(decode_structured_list(c1)) == 1

      # Prune oldest row without appending: prev_last_id (3) + 1 >= first_id (2) -> replace_rows = 2.
      {[c2], caches} = StructuredListEncoder.encode([model.(2, ["b", "c"])], caches)
      assert replace_rows_byte(decode_structured_list(c2)) == 2

      # Prune overrun: prev_last_id (3) + 1 < first_id (6) -> replace_rows = 1.
      {[c3], _caches} = StructuredListEncoder.encode([model.(6, ["f"])], caches)
      assert replace_rows_byte(decode_structured_list(c3)) == 1
    end
  end

  describe "SessionsSidebar monotonic offer, ascending wire IDs, and :needs_you replacement" do
    test "offer counter stays strictly monotonic across close and reopen" do
      s0 = %SessionsSidebar{}
      s1 = SessionsSidebar.open(s0)
      assert s1.offer > 0
      s2 = SessionsSidebar.close(s1)
      assert s2.offer == 0
      assert s2.offer_seq == s1.offer
      s3 = SessionsSidebar.open(s2)
      assert s3.offer > s1.offer
    end

    test "reorders advance offer while keeping strictly ascending wire IDs 1..N" do
      state = TestHelpers.base_state(port_manager: nil)

      saved_a = [
        %{id: "s1", title: "One", project_path: "/p", last_message_at: 2_000, turn_count: 1},
        %{id: "s2", title: "Two", project_path: "/p", last_message_at: 1_000, turn_count: 1}
      ]

      state = SessionsSidebarWorkflow.open(state, saved_sessions: saved_a, now: 5_000)
      %TraditionalState{} = shell1 = state.shell_runtime.state
      sb1 = TraditionalState.sessions_sidebar(shell1)

      # Row 1 is the "Today" section header; rows 2 and 3 are the two session rows in display order.
      assert Map.keys(sb1.offered_rows) |> Enum.sort() == [1, 2, 3]

      saved_b = [
        %{id: "s2", title: "Two", project_path: "/p", last_message_at: 4_000, turn_count: 1},
        %{id: "s1", title: "One", project_path: "/p", last_message_at: 2_000, turn_count: 1}
      ]

      state2 =
        SessionsSidebarWorkflow.refresh_after_conversation_change(state,
          saved_sessions: saved_b,
          now: 5_000
        )

      %TraditionalState{} = shell2 = state2.shell_runtime.state
      sb2 = TraditionalState.sessions_sidebar(shell2)
      assert sb2.offer > sb1.offer
      assert Map.keys(sb2.offered_rows) |> Enum.sort() == [1, 2, 3]
      assert sb2.offered_rows != sb1.offered_rows

      # The same row number now names a different conversation. A delayed visit must not open it.
      assert sb1.offered_rows[2] == "session:s1"
      assert sb2.offered_rows[2] == "session:s2"
      opts = [saved_sessions: saved_b, now: 5_000]

      assert ^state2 =
               SessionsSidebarWorkflow.handle_surface_action(state2, sb1.offer, "visit", 2, opts)
    end

    test "same-offer :needs_you row expansion emits replace_rows = 1 instead of replace_rows = 0" do
      base_row = %Row{
        id: 1,
        glyph: :waiting,
        tone: :warning,
        title: "Fix",
        subtitle: "Needs you · diff"
      }

      expanded_row = %{
        base_row
        | subtitle: "Needs you",
          badge: "diff",
          actions: [
            %Control{kind: :row_action, key: "y", label: "Allow once", action_id: "approve_once"}
          ]
      }

      list1 = %StructuredList{
        surface_id: :extension_sidebar,
        instance_id: SessionsSidebarBuilder.instance_id(),
        placement: :sidebar,
        offer: 42,
        focused?: true,
        selected_id: 2,
        rows: [base_row, %Row{id: 2, title: "Other"}]
      }

      {[cmd1], caches} = StructuredListEncoder.encode([list1], Caches.new())
      assert replace_rows_byte(decode_structured_list(cmd1)) == 1

      list2 = %{list1 | selected_id: 1, rows: [expanded_row, %Row{id: 2, title: "Other"}]}
      {[cmd2], _caches} = StructuredListEncoder.encode([list2], caches)
      assert replace_rows_byte(decode_structured_list(cmd2)) == 1
    end
  end

  describe "dirty_paths_rev, git_degraded?, and hidden Home guard" do
    test "BufferLifecycle.dirty_paths_rev bumps strictly when dirty set changes and stays idempotent" do
      pid = self()
      lc0 = %BufferLifecycle{}
      assert BufferLifecycle.dirty_paths_rev(lc0) == 0

      lc1 = BufferLifecycle.mark_dirty(lc0, pid, "/tmp/a.ex")
      assert BufferLifecycle.dirty_paths_rev(lc1) == 1
      assert MapSet.member?(BufferLifecycle.dirty_paths(lc1), Path.expand("/tmp/a.ex"))

      lc2 = BufferLifecycle.mark_dirty(lc1, pid, "/tmp/a.ex")
      assert BufferLifecycle.dirty_paths_rev(lc2) == 1

      lc3 = BufferLifecycle.mark_clean(lc2, pid)
      assert BufferLifecycle.dirty_paths_rev(lc3) == 2
      assert BufferLifecycle.dirty_paths(lc3) == MapSet.new()
    end

    test "StatusBar.Data.git_degraded?/1 returns false without GenServer.call for untracked paths" do
      refute StatusBarData.git_degraded?(nil)
      refute StatusBarData.git_degraded?("/nonexistent/untracked/file.ex")
    end

    test "FrameIntent.home_facts/1 skips Home derivation when Home is not showing" do
      state = TestHelpers.base_state(port_manager: nil)
      facts = FrameIntent.home_facts(state)
      assert facts.tasks == []
      assert facts.installing_count == 0
      assert facts.review_count == 0
      assert facts.model_label == ""
      assert facts.thinking_label == ""
      assert facts.pinned_paths == MapSet.new()
      assert facts.edited_paths == MapSet.new()
      assert facts.git_status_available? == false
    end

    test "BufferLifecycle clears dirty state on undo-to-clean event and updates on file path rebind" do
      pid = self()
      state = TestHelpers.base_state(port_manager: nil)

      local_file = fn path ->
        expanded = Path.expand(path)

        %{
          key: expanded,
          path: expanded,
          visit: expanded,
          basename: Path.basename(expanded),
          root_paths: nil
        }
      end

      lc =
        state.buffer_lifecycle
        |> BufferLifecycle.record_file_identity(pid, {:local, local_file.("/project/a.ex")})

      state = %{state | buffer_lifecycle: lc}

      dirty_event = %Minga.Events.BufferChangedEvent{
        buffer: pid,
        source: :user,
        sequence: 1,
        dirty?: true
      }

      {state, _effects} =
        MingaEditor.Handlers.FileEventHandler.handle(
          state,
          {:minga_event, :buffer_changed, dirty_event}
        )

      assert BufferLifecycle.dirty_paths_rev(state.buffer_lifecycle) == 1

      assert MapSet.member?(
               BufferLifecycle.dirty_paths(state.buffer_lifecycle),
               Path.expand("/project/a.ex")
             )

      # Rebinding the dirty buffer's local path replaces the old path and bumps dirty_paths_rev.
      rebound =
        BufferLifecycle.record_file_identity(
          state.buffer_lifecycle,
          pid,
          {:local, local_file.("/project/b.ex")}
        )

      assert BufferLifecycle.dirty_paths_rev(rebound) == 2
      refute MapSet.member?(BufferLifecycle.dirty_paths(rebound), Path.expand("/project/a.ex"))
      assert MapSet.member?(BufferLifecycle.dirty_paths(rebound), Path.expand("/project/b.ex"))
      state = %{state | buffer_lifecycle: rebound}

      # Undoing back to clean clears dirty state and bumps dirty_paths_rev.
      clean_event = %Minga.Events.BufferChangedEvent{
        buffer: pid,
        source: :user,
        sequence: 2,
        dirty?: false
      }

      {state, _effects} =
        MingaEditor.Handlers.FileEventHandler.handle(
          state,
          {:minga_event, :buffer_changed, clean_event}
        )

      assert BufferLifecycle.dirty_paths_rev(state.buffer_lifecycle) == 3
      assert BufferLifecycle.dirty_paths(state.buffer_lifecycle) == MapSet.new()
    end
  end

  describe "blocker regression tests for dep_key completeness" do
    test "FileTreeBuilder.dep_key/1 and FileTreeState.chrome_key/1 change on rename, equal-size expand/collapse, and same-count replace" do
      alias Minga.Project.FileTree, as: ProjectTree
      alias MingaEditor.RenderModel.UI.FileTreeBuilder
      alias MingaEditor.State.FileTree, as: FileTreeState

      entry = fn name, dir? ->
        %{path: "/proj/#{name}", name: name, dir?: dir?, depth: 0, last_child?: false, guides: []}
      end

      ctx_for = fn ft ->
        state = TestHelpers.base_state(port_manager: nil)
        ws = %{state.workspace | file_tree: ft}
        input = Input.from_editor_state(%{state | workspace: ws})
        MingaEditor.Frontend.Emit.Context.from_input(input)
      end

      base_tree =
        ProjectTree.new("/proj")
        |> ProjectTree.put_entries([entry.("a", true), entry.("b.ex", false)])
        |> Map.put(:expanded, MapSet.new(["/proj", "/proj/a"]))

      ft0 = FileTreeState.open(%FileTreeState{}, base_tree, nil)
      dk0 = FileTreeBuilder.dep_key(ctx_for.(ft0))
      ck0 = FileTreeState.chrome_key(ft0)
      {cmd0, caches0} = FileTreeEncoder.encode(FileTreeBuilder.build(ctx_for.(ft0)), Caches.new())
      assert is_binary(cmd0)

      # Rename with identical entry count and expanded size.
      renamed_tree =
        ProjectTree.put_entries(base_tree, [entry.("a", true), entry.("c.ex", false)])

      ft1 = FileTreeState.replace_tree(ft0, renamed_tree)
      dk1 = FileTreeBuilder.dep_key(ctx_for.(ft1))
      ck1 = FileTreeState.chrome_key(ft1)
      assert FileTreeState.content_revision(ft1) > FileTreeState.content_revision(ft0)
      assert dk1 != dk0
      assert ck1 != ck0
      {cmd1, _caches1} = FileTreeEncoder.encode(FileTreeBuilder.build(ctx_for.(ft1)), caches0)
      assert is_binary(cmd1)

      # Equal-size expand + collapse swap.
      swapped_expanded = %{renamed_tree | expanded: MapSet.new(["/proj", "/proj/other"])}
      ft2 = FileTreeState.replace_tree(ft1, swapped_expanded)
      assert FileTreeState.content_revision(ft2) > FileTreeState.content_revision(ft1)
      assert FileTreeBuilder.dep_key(ctx_for.(ft2)) != dk1
      assert FileTreeState.chrome_key(ft2) != ck1

      # Same-count create + delete (replacing both entries).
      replaced_entries =
        ProjectTree.put_entries(swapped_expanded, [entry.("x", true), entry.("y.ex", false)])

      ft3 = FileTreeState.replace_tree(ft2, replaced_entries)
      assert FileTreeState.content_revision(ft3) > FileTreeState.content_revision(ft2)
      assert FileTreeBuilder.dep_key(ctx_for.(ft3)) != FileTreeBuilder.dep_key(ctx_for.(ft2))
      assert FileTreeState.chrome_key(ft3) != FileTreeState.chrome_key(ft2)
    end

    test "PickerBuilder.dep_key/1 invalidates on buffer preview version/highlight revision, theme.editor.fg, empty text, and in-place item updates" do
      alias MingaEditor.RenderModel.UI.PickerBuilder
      alias MingaEditor.State.Picker, as: PickerState
      alias MingaEditor.State.Picker.ActivationOffer
      alias MingaEditor.UI.Picker, as: UIPicker
      alias MingaEditor.UI.Picker.Empty
      alias MingaEditor.UI.Picker.Item

      item_a = %Item{id: 0, label: "foo.ex", annotation: "1 line"}
      item_a_updated = %Item{id: 0, label: "foo.ex", annotation: "2 lines"}

      picker0 = %UIPicker{title: "Buffers", items: [item_a], filtered: [item_a], selected: 0}
      offer0 = ActivationOffer.refresh(%ActivationOffer{generation: 1}, picker0, 1)
      ps0 = %PickerState{picker: picker0, activation_offer: offer0}

      make_ctx = fn ps, opts ->
        state = TestHelpers.base_state(port_manager: nil)
        shell = state.shell_runtime.state

        shell =
          TraditionalState.open_modal(
            shell,
            {:picker, %MingaEditor.State.ModalOverlay.Picker{picker_ui: ps}},
            nil
          )

        state = %{state | shell_runtime: %{state.shell_runtime | state: shell}}
        buf_pid = Keyword.get(opts, :buf_pid, self())
        ws = %{state.workspace | buffers: %{state.workspace.buffers | list: [buf_pid]}}
        state = %{state | workspace: ws}

        state =
          case Keyword.get(opts, :hl_rev) do
            nil ->
              state

            rev ->
              revs = Map.put(state.parser.highlighting.revisions, buf_pid, rev)
              hl = %{state.parser.highlighting | revisions: revs}
              %{state | parser: %{state.parser | highlighting: hl}}
          end

        input = Input.from_editor_state(state)

        input =
          case Keyword.get(opts, :editor_fg) do
            nil ->
              input

            fg ->
              frame = %{
                input.intent.frame
                | theme: %{
                    input.intent.frame.theme
                    | editor: %{input.intent.frame.theme.editor | fg: fg}
                  }
              }

              %{input | intent: %{input.intent | frame: frame}}
          end

        input =
          case Keyword.get(opts, :buf_ver) do
            nil -> input
            ver -> %{input | intent: %{input.intent | buffer_versions: %{buf_pid => ver}}}
          end

        MingaEditor.Frontend.Emit.Context.from_input(input)
      end

      ctx0 = make_ctx.(ps0, buf_ver: 1, hl_rev: 1)
      dk0 = PickerBuilder.dep_key(ctx0)

      # Buffer preview version change.
      assert PickerBuilder.dep_key(make_ctx.(ps0, buf_ver: 2, hl_rev: 1)) != dk0
      # Highlight revision change.
      assert PickerBuilder.dep_key(make_ctx.(ps0, buf_ver: 1, hl_rev: 2)) != dk0
      # Theme editor.fg change.
      assert PickerBuilder.dep_key(make_ctx.(ps0, buf_ver: 1, hl_rev: 1, editor_fg: 0x112233)) !=
               dk0

      # In-place item metadata change keeps offer identity while invalidating dep_key and chrome_key.
      picker1 = %{picker0 | items: [item_a_updated], filtered: [item_a_updated]}
      offer1 = ActivationOffer.refresh(offer0, picker1, 1)
      assert offer1.generation == offer0.generation
      assert offer1.list_revision == offer0.list_revision
      assert offer1.content_revision == offer0.content_revision + 1
      ps1 = %{ps0 | picker: picker1, activation_offer: offer1}
      assert PickerBuilder.dep_key(make_ctx.(ps1, buf_ver: 1, hl_rev: 1)) != dk0
      assert PickerState.chrome_key(ps1) != PickerState.chrome_key(ps0)

      # Empty-state text change while picker.empty stays non-nil.
      e0 = %Empty{glyph: "?", title: "No matches", why: "reason A", rows: []}
      e1 = %Empty{glyph: "?", title: "No matches", why: "reason B", rows: []}
      ps_e0 = %{ps0 | picker: %{picker0 | empty: e0}}
      ps_e1 = %{ps0 | picker: %{picker0 | empty: e1}}

      assert PickerBuilder.dep_key(make_ctx.(ps_e0, [])) !=
               PickerBuilder.dep_key(make_ctx.(ps_e1, []))
    end

    test "TasksDrawerBuilder.slice_dep_key/2 invalidates when conversation_scopes changes" do
      alias MingaEditor.RenderModel.UI.TasksDrawerBuilder

      base_slice = %{
        tasks: %MingaEditor.Agent.Tasks{},
        drawers: %MingaEditor.Shell.Traditional.Drawers{},
        focused?: true,
        covered_title: nil,
        width: 80,
        retryable_starts: MapSet.new(),
        ticking?: false,
        conversation_scopes: %{}
      }

      k0 = TasksDrawerBuilder.slice_dep_key(base_slice, 10)

      scoped = %{
        base_slice
        | conversation_scopes: %{"t1" => {"t1", self(), nil, "/proj"}}
      }

      k1 = TasksDrawerBuilder.slice_dep_key(scoped, 10)
      assert k1 != k0

      rescoped = %{
        base_slice
        | conversation_scopes: %{"t1" => {"t1", self(), nil, "/other"}}
      }

      assert TasksDrawerBuilder.slice_dep_key(rescoped, 10) != k1
    end

    test "EmptyStateBuilder.dep_key/1 invalidates on recent_visits, project_visits, canonical_projects, and waiting" do
      alias MingaEditor.RenderModel.UI.EmptyStateBuilder
      alias MingaEditor.State.Launchpad

      ctx_for = fn lp ->
        state = TestHelpers.base_state(port_manager: nil)
        active_id = state.workspace.windows.active
        active_win = %{state.workspace.windows.map[active_id] | content: {:empty, :semantic}}

        wins = %{
          state.workspace.windows
          | map: Map.put(state.workspace.windows.map, active_id, active_win)
        }

        ws = %{state.workspace | launchpad: lp, windows: wins}
        input = Input.from_editor_state(%{state | workspace: ws})
        MingaEditor.Frontend.Emit.Context.from_input(input)
      end

      lp0 = %Launchpad{root: "/proj", place: :project}
      k0 = EmptyStateBuilder.dep_key(ctx_for.(lp0))

      assert EmptyStateBuilder.dep_key(ctx_for.(%{lp0 | recent_visits: %{"/proj/a.ex" => 100}})) !=
               k0

      assert EmptyStateBuilder.dep_key(ctx_for.(%{lp0 | project_visits: %{"/proj" => 200}})) != k0

      assert EmptyStateBuilder.dep_key(
               ctx_for.(%{lp0 | canonical_projects: %{"/proj" => "/real/proj"}})
             ) != k0

      assert EmptyStateBuilder.dep_key(ctx_for.(%{lp0 | waiting: MapSet.new(["/proj"])})) != k0
    end
  end

  describe "PR #6405 review blocker regression tests" do
    test "SessionsSidebar rendered row ID matches active offer even when now is not minute-aligned, and rollover publishes new offer" do
      base_now = 86_415_000
      recent_at = 86_400_000
      old_at = 0

      saved = [
        %{
          id: "recent",
          title: "Recent",
          project_path: "/p",
          last_message_at: recent_at,
          turn_count: 1
        },
        %{id: "old", title: "Old", project_path: "/p", last_message_at: old_at, turn_count: 1}
      ]

      state = TestHelpers.base_state(port_manager: nil)
      state = SessionsSidebarWorkflow.open(state, saved_sessions: saved, now: base_now)
      %TraditionalState{} = shell = state.shell_runtime.state
      sidebar = TraditionalState.sessions_sidebar(shell)
      assert sidebar.offer_minute_bucket == div(base_now, 60_000)

      input = Input.from_editor_state(state)
      slice = input.intent.frame.sessions_sidebar_slice
      assert slice.minute_bucket == sidebar.offer_minute_bucket

      rendered = SessionsSidebarBuilder.build_from_slice(slice, saved_sessions: saved)
      old_row = Enum.find(rendered.rows, &(&1.title == "Old"))
      assert old_row != nil
      assert Map.fetch!(sidebar.offered_rows, old_row.id) == "session:old"

      # Crossing into the next minute updates offer_minute_bucket and keeps rendered IDs aligned with the offer.
      next_now = base_now + 60_000

      rebound =
        SessionsSidebarWorkflow.rebind_if_catalog_stale(state,
          saved_sessions: saved,
          now: next_now
        )

      %TraditionalState{} = rebound_shell = rebound.shell_runtime.state
      rebound_sidebar = TraditionalState.sessions_sidebar(rebound_shell)
      assert rebound_sidebar.offer_minute_bucket == div(next_now, 60_000)
    end

    test "SessionsSidebar advances rendered age from 15m to 45m across a 30-minute rollover with unchanged catalog" do
      created_at = 0
      t1 = 15 * 60_000
      t2 = 45 * 60_000

      saved = [
        %{
          id: "s1",
          title: "Alpha",
          project_path: "/p",
          last_message_at: created_at,
          turn_count: 1
        }
      ]

      state = TestHelpers.base_state(port_manager: nil)
      state = SessionsSidebarWorkflow.open(state, saved_sessions: saved, now: t1)
      slice1 = Input.from_editor_state(state).intent.frame.sessions_sidebar_slice
      model1 = SessionsSidebarBuilder.build_from_slice(slice1, saved_sessions: saved)
      row1 = Enum.find(model1.rows, &(&1.title == "Alpha"))
      assert row1.meta == "15m"

      # Advancing the clock by 30 minutes refreshes offer_minute_bucket and updates the rendered age.
      state2 =
        SessionsSidebarWorkflow.rebind_if_catalog_stale(state, saved_sessions: saved, now: t2)

      slice2 = Input.from_editor_state(state2).intent.frame.sessions_sidebar_slice
      model2 = SessionsSidebarBuilder.build_from_slice(slice2, saved_sessions: saved)
      row2 = Enum.find(model2.rows, &(&1.title == "Alpha"))
      assert row2.meta == "45m"

      # Renderer.render_buffer/1 also refreshes offer_minute_bucket before building the frame intent.
      {:ok, renderer} =
        start_supervised(
          {MingaEditor.Renderer.Server, name: nil, editor_pid: nil, require_ack?: false}
        )

      reader = MingaEditor.Renderer.Server.text_interaction_reader(renderer)

      state3 = %{
        state
        | render: MingaEditor.State.Render.connect_renderer(state.render, renderer, reader)
      }

      rendered = MingaEditor.Renderer.render_buffer(state3)
      %TraditionalState{} = rendered_shell = rendered.shell_runtime.state
      rendered_sidebar = TraditionalState.sessions_sidebar(rendered_shell)
      assert rendered_sidebar.offer_minute_bucket > div(t1, 60_000)
    end

    @tag :tmp_dir
    test "FileSource opened from a conversation still schedules async GUI disk preview", %{
      tmp_dir: dir
    } do
      file = Path.join(dir, "hello.txt")
      File.write!(file, "preview body")
      {:ok, root} = Minga.Project.Root.directory(dir)
      {:ok, candidate} = MingaEditor.UI.Picker.ProjectFileCandidate.new(root, "hello.txt")

      item = %MingaEditor.UI.Picker.Item{
        id: candidate,
        label: "hello.txt",
        meta: %{conversation_origin: :active_chat}
      }

      picker = %MingaEditor.UI.Picker{
        title: "Find file",
        items: [item],
        filtered: [item],
        selected: 0
      }

      ps = %MingaEditor.State.Picker{
        picker: picker,
        source: MingaEditor.UI.Picker.FileSource,
        load_status: :ready
      }

      task_sup = start_supervised!(Task.Supervisor)
      scheduler = start_supervised!({MingaEditor.EffectScheduler, task_supervisor: task_sup})
      :ok = MingaEditor.EffectScheduler.attach(scheduler, self())
      state = TestHelpers.base_state(port_manager: nil)
      state = %{state | effect_scheduler: scheduler}
      %TraditionalState{} = shell = state.shell_runtime.state

      shell =
        TraditionalState.open_modal(
          shell,
          {:picker, %MingaEditor.State.ModalOverlay.Picker{picker_ui: ps}},
          nil
        )

      state = %{state | shell_runtime: %{state.shell_runtime | state: shell}}

      updated = MingaEditor.PickerUI.handle_key(state, ?j, 2)
      %TraditionalState{modal: {:picker, payload}} = updated.shell_runtime.state
      assert match?({:pending, _ref, ^candidate}, payload.picker_ui.file_preview)
    end

    test "UI.Builder.build_ui_cached/3 reuses memoized Observatory, EditTimeline, and extension sidebars across unchanged edits" do
      state = TestHelpers.base_state(port_manager: nil)
      %TraditionalState{} = shell = state.shell_runtime.state

      snap = %Minga.SystemObserver.ProcessSnapshot{
        memory: 4096,
        message_queue_len: 0,
        reductions: 100
      }

      tree = %Minga.SystemObserver.TreeNode{
        pid: self(),
        snapshot: snap,
        children: [],
        depth: 0
      }

      obs_data = %MingaEditor.Observatory.Data{
        visible: true,
        tree: tree,
        samples: [],
        offer_id: 7
      }

      obs = %MingaEditor.Shell.Traditional.Observatory{visible: true, data: obs_data, offer_id: 7}
      shell = %{shell | sidebars: %{shell.sidebars | observatory: obs}}
      state = %{state | shell_runtime: %{state.shell_runtime | state: shell}}

      input = Input.from_editor_state(state)
      ctx1 = MingaEditor.Frontend.Emit.Context.from_input(input)
      {ui1, cache1} = MingaEditor.RenderModel.UI.Builder.build_ui_cached(ctx1, nil, nil)

      obs1 = Enum.find(ui1.structured_lists, &(&1.surface_id == :observatory))
      assert obs1 != nil
      assert obs1.dep_key != nil
      assert obs1.rows != []

      ctx2 = %{ctx1 | surface_cache: cache1}
      {ui2, cache2} = MingaEditor.RenderModel.UI.Builder.build_ui_cached(ctx2, nil, nil)
      obs2 = Enum.find(ui2.structured_lists, &(&1.surface_id == :observatory))

      assert cache2 == cache1
      assert obs1 === obs2
    end

    test "UI.Builder.build_ui_cached/3 reuses memoized Tools drawer across unchanged buffer edits and StructuredListEncoder skips unchanged rows" do
      recipe = %Minga.Tool.Recipe{
        name: :stylua,
        label: "stylua",
        description: "Lua formatter",
        provides: ["stylua"],
        method: :cargo,
        package: "stylua",
        category: :formatter,
        languages: [:lua]
      }

      statuses = [
        %{recipe: recipe, status: :not_installed, installed_version: nil, error_reason: nil}
      ]

      drawer = MingaEditor.Shell.Traditional.ToolsDrawer.new(1, statuses, :all)
      state = TestHelpers.base_state(port_manager: nil)
      %TraditionalState{} = shell = state.shell_runtime.state

      shell =
        TraditionalState.open_snapshot_drawer(
          shell,
          MingaEditor.Shell.Traditional.ToolsDrawerWorkflow,
          drawer
        )

      state = %{state | shell_runtime: %{state.shell_runtime | state: shell}}

      input = Input.from_editor_state(state)
      ctx1 = MingaEditor.Frontend.Emit.Context.from_input(input)
      {ui1, cache1} = MingaEditor.RenderModel.UI.Builder.build_ui_cached(ctx1, nil, nil)

      tools1 = Enum.find(ui1.structured_lists, &(&1.surface_id == :snapshot_drawer))
      assert tools1 != nil
      assert tools1.title == "Tools"
      assert tools1.rows != []

      # Second frame with identical drawer state hits SurfaceCache and returns the exact same struct/rows.
      ctx2 = %{ctx1 | surface_cache: cache1}
      {ui2, cache2} = MingaEditor.RenderModel.UI.Builder.build_ui_cached(ctx2, nil, nil)
      tools2 = Enum.find(ui2.structured_lists, &(&1.surface_id == :snapshot_drawer))
      assert cache2 == cache1
      assert tools1 === tools2

      # StructuredListEncoder emits once and returns a no-op on the second frame.
      {cmds1, caches1} = StructuredListEncoder.encode([tools1], Caches.new())
      assert cmds1 != nil
      {cmds2, caches2} = StructuredListEncoder.encode([tools2], caches1)
      assert cmds2 == nil
      assert caches2 == caches1
    end

    @tag :tmp_dir
    test "Find File previews unsaved buffer edits for ordinary results and disk text for conversation-origin results",
         %{tmp_dir: dir} do
      file = Path.join(dir, "dirty.txt")
      File.write!(file, "saved disk text")
      buf = start_supervised!({Minga.Buffer, file_path: file})
      :ok = Minga.Buffer.replace_content(buf, "unsaved buffer text")

      {:ok, root} = Minga.Project.Root.directory(dir)
      {:ok, candidate} = MingaEditor.UI.Picker.ProjectFileCandidate.new(root, "dirty.txt")
      {:ok, disk_lines} = MingaEditor.UI.Picker.FilePreview.read(file)

      build_ctx = fn item, buf_ver ->
        picker = %MingaEditor.UI.Picker{
          title: "Files",
          items: [item],
          filtered: [item],
          selected: 0
        }

        ps = %MingaEditor.State.Picker{
          picker: picker,
          source: MingaEditor.UI.Picker.FileSource,
          load_status: :ready,
          file_preview: {:resolved, candidate, disk_lines}
        }

        state = TestHelpers.base_state(port_manager: nil)
        ws = %{state.workspace | buffers: %{state.workspace.buffers | list: [buf]}}
        %TraditionalState{} = shell = state.shell_runtime.state

        shell =
          TraditionalState.open_modal(
            shell,
            {:picker, %MingaEditor.State.ModalOverlay.Picker{picker_ui: ps}},
            nil
          )

        state =
          %{
            state
            | workspace: ws,
              shell_runtime: %{state.shell_runtime | state: shell}
          }
          |> MingaEditor.State.record_buffer_identity(
            buf,
            {:local,
             %{
               key: file,
               path: file,
               visit: file,
               basename: Path.basename(file),
               root_paths: nil
             }}
          )

        input = Input.from_editor_state(state)
        input = %{input | intent: %{input.intent | buffer_versions: %{buf => buf_ver}}}
        MingaEditor.Frontend.Emit.Context.from_input(input)
      end

      ordinary_item = %MingaEditor.UI.Picker.Item{id: candidate, label: "dirty.txt", meta: %{}}
      ctx1 = build_ctx.(ordinary_item, 1)
      ctx2 = build_ctx.(ordinary_item, 2)
      fg = ctx1.intent.frame.theme.editor.fg
      model = MingaEditor.RenderModel.UI.PickerBuilder.build(ctx1)
      assert model.preview_lines == [[{"unsaved buffer text", fg, false}]]

      assert MingaEditor.RenderModel.UI.PickerBuilder.dep_key(ctx2) !=
               MingaEditor.RenderModel.UI.PickerBuilder.dep_key(ctx1)

      conv_item = %MingaEditor.UI.Picker.Item{
        id: candidate,
        label: "dirty.txt",
        meta: %{conversation_origin: :active_chat}
      }

      conv_ctx = build_ctx.(conv_item, 1)
      conv_model = MingaEditor.RenderModel.UI.PickerBuilder.build(conv_ctx)
      assert conv_model.preview_lines == [[{"saved disk text", fg, false}]]
    end
  end
end
