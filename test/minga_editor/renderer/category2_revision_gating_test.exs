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
  alias MingaAgent.SessionCatalog
  alias MingaEditor.RenderModel.UI.SessionsSidebarBuilder
  alias MingaEditor.RenderPipeline.{FrameIntent, Input, Intent}

  alias MingaEditor.Renderer.{
    AckLease,
    FrameAttempt,
    FrameHandler,
    StaleIntentError,
    State,
    SurfaceCache
  }

  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Shell.Traditional.SessionsSidebarWorkflow
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State.{BufferLifecycle, SessionsSidebar}
  alias MingaEditor.StatusBar.Data, as: StatusBarData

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
  end
end
