defmodule MingaEditor.ScrollFirstPrinciplesTest do
  @moduledoc """
  First-principles regression tests for the BEAM scroll ownership and reconciliation invariants
  defined in `specs/scroll/Scroll.tla`.
  """

  use ExUnit.Case, async: true

  alias Minga.Buffer.EditDelta
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Buffer.RendererConsume
  alias Minga.Editing.Fold.Range, as: FoldRange
  alias Minga.Events.BufferChangedEvent
  alias MingaEditor.FoldMap
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Frontend.Protocol.ScrollBatch
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.Layout
  alias MingaEditor.Mouse
  alias MingaEditor.RenderPipeline
  alias MingaEditor.RenderPipeline.BufferPrefetch
  alias MingaEditor.Renderer.BufferChanges
  alias MingaEditor.Renderer.EditHistory
  alias MingaEditor.Renderer.RenderReceipt
  alias MingaEditor.Renderer.RenderWindow
  alias MingaEditor.Renderer.State, as: RendererState
  alias MingaEditor.Renderer.WindowCache
  alias MingaEditor.Renderer.WindowObservation
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Startup
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Windows
  alias MingaEditor.Viewport
  alias MingaEditor.Window
  alias MingaEditor.WindowTree
  alias Minga.RenderModel.Window.ScrollAuthority

  defp build_state(content, opts) do
    id = :erlang.unique_integer([:positive])
    events_registry = :"#{__MODULE__}.Events.#{id}"
    sidebar_name = :"#{__MODULE__}.Sidebar.#{id}"
    project_root = Path.join(System.tmp_dir!(), "minga-scroll-fp-#{id}")
    File.rm_rf!(project_root)
    File.mkdir_p!(project_root)

    start_supervised!({Minga.Events, name: events_registry}, id: {:events, id})

    start_supervised!({MingaEditor.Extension.Sidebar, name: sidebar_name, notify: false},
      id: {:sidebar, id}
    )

    options_server =
      start_supervised!({Minga.Config.Options, name: nil, events_registry: events_registry},
        id: {:options, id}
      )

    buffer =
      start_supervised!(
        {BufferProcess,
         content: content, events_registry: events_registry, options_server: options_server},
        id: {:buffer, id}
      )

    BufferProcess.set_option(buffer, :clipboard, :none)

    state =
      Startup.build_initial_state(
        port_manager: nil,
        buffer: buffer,
        width: Keyword.get(opts, :width, 40),
        height: Keyword.get(opts, :height, 10),
        editing_model: :vim,
        options_server: options_server,
        events_registry: events_registry,
        sidebar_registry: sidebar_name,
        project_root: project_root,
        suppress_tool_prompts: true
      )

    frontend =
      MingaEditor.State.Frontend.accept_capabilities(
        state.frontend,
        %Capabilities{frontend_type: :native_gui}
      )

    {%{state | frontend: frontend}, buffer}
  end

  defp lines_doc(count), do: Enum.map_join(0..(count - 1), "\n", &"line #{&1}")

  # The token an editor jump issues from `token`: the editor half advances and the renderer half restarts.
  defp editor_jump_from(token),
    do: ScrollAuthority.pack(ScrollAuthority.editor_part(token) + 1, 0)

  describe "ScrollBatch fencing (JumpWins)" do
    test "stale authoritative_scroll_seq wheel intent is ignored while echoing scroll_ack" do
      {state, buffer} = build_state(lines_doc(100), width: 40, height: 10)
      win_id = state.workspace.windows.active
      seq_v0 = BufferProcess.render_snapshot(buffer, 0, 0).change_sequence

      # Simulate BEAM jump that moved viewport to line 50 and incremented authoritative_scroll_seq.
      jumped_win =
        state.workspace.windows.map[win_id]
        |> then(&%{&1 | viewport: Viewport.put_top(&1.viewport, 50), last_jump_pos: {50, 0}})
        |> Window.mark_authoritative_scroll()

      state =
        put_in(
          state.workspace.windows,
          Windows.replace_window(state.workspace.windows, win_id, jumped_win)
        )

      auth_now = Window.authoritative_scroll_seq(jumped_win)

      # Pre-jump wheel intent targeting line 10 carries stale authoritative_scroll_seq = 0.
      stale_batch = %ScrollBatch{
        window_id: win_id,
        anchored?: true,
        delta_rows: 3,
        direction: :down,
        seq: 42,
        anchor_line: 10,
        anchor_offset: 0,
        buffer_sequence: seq_v0,
        authoritative_scroll_seq: 0,
        fold_generation: 0,
        content_epoch: Window.content_epoch(jumped_win)
      }

      after_stale = Mouse.handle_scroll_batch(state, stale_batch)
      updated = after_stale.workspace.windows.map[win_id]

      assert updated.viewport.top == 50
      assert updated.last_jump_pos == {50, 0}
      assert updated.scroll_ack == 42
      assert Window.authoritative_scroll_seq(updated) == auth_now
      assert updated.scroll_detach_cursor == nil
    end

    test "stale fold_generation wheel intent triggers resync without moving top and echoes scroll_ack" do
      {state, buffer} = build_state(lines_doc(80), width: 40, height: 10)
      win_id = state.workspace.windows.active
      seq_v0 = BufferProcess.render_snapshot(buffer, 0, 0).change_sequence

      folded =
        state.workspace.windows.map[win_id]
        |> then(&%{&1 | viewport: Viewport.put_top(&1.viewport, 20)})
        |> Window.mark_scroll_echo()
        |> Window.fold_at(5, [FoldRange.new!(5, 10)])

      auth_before = Window.authoritative_scroll_seq(folded)
      assert folded.fold_generation > 0

      state =
        put_in(
          state.workspace.windows,
          Windows.replace_window(state.workspace.windows, win_id, folded)
        )

      stale_fold_batch = %ScrollBatch{
        window_id: win_id,
        anchored?: true,
        delta_rows: 5,
        direction: :down,
        seq: 17,
        anchor_line: 25,
        anchor_offset: 0,
        buffer_sequence: seq_v0,
        authoritative_scroll_seq: auth_before,
        fold_generation: 0,
        content_epoch: Window.content_epoch(folded)
      }

      after_batch = Mouse.handle_scroll_batch(state, stale_fold_batch)
      updated = after_batch.workspace.windows.map[win_id]

      assert updated.viewport.top == 15
      assert FoldMap.visible_to_buffer(updated.fold_map, updated.viewport.top) == 20
      assert updated.scroll_ack == 17
      assert updated.scroll_echo_anchor == nil
      assert Window.authoritative_scroll_seq(updated) == editor_jump_from(auth_before)
    end
  end

  describe "Atomic ScrollBatch edit rebasing (TextStays & NoBackstep)" do
    test "concurrent insertion above view rebases anchored ScrollBatch target to preserve identity" do
      {state, buffer} = build_state(lines_doc(100), width: 40, height: 10)
      win_id = state.workspace.windows.active
      snap0 = BufferProcess.render_snapshot(buffer, 0, 0)

      # User initiated wheel to line 40 in snap0.change_sequence.
      # Concurrently, 2 lines are inserted at line 0 on BEAM before ScrollBatch is processed.
      :ok = BufferProcess.apply_edit(buffer, 0, 0, 0, 0, "new1\nnew2\n", :user)
      win0 = state.workspace.windows.map[win_id]

      delta1 = EditDelta.insertion(0, {0, 0}, "new1\n", {1, 0})
      delta2 = EditDelta.insertion(0, {0, 0}, "new2\n", {1, 0})

      shifted_win =
        win0
        |> then(&%{&1 | viewport: Viewport.put_top(&1.viewport, 37)})
        |> Window.apply_buffer_edit(delta1, :reveal, nil, {99, 100})
        |> Window.apply_buffer_edit(delta2, :reveal, nil, {100, 101})

      state =
        put_in(
          state.workspace.windows,
          Windows.replace_window(state.workspace.windows, win_id, shifted_win)
        )

      batch = %ScrollBatch{
        window_id: win_id,
        anchored?: true,
        delta_rows: 3,
        direction: :down,
        seq: 5,
        anchor_line: 40,
        anchor_offset: 0,
        buffer_sequence: snap0.change_sequence,
        authoritative_scroll_seq: Window.authoritative_scroll_seq(shifted_win),
        fold_generation: shifted_win.fold_generation,
        content_epoch: Window.content_epoch(shifted_win)
      }

      after_batch = Mouse.handle_scroll_batch(state, batch)
      updated = after_batch.workspace.windows.map[win_id]

      # Rebased anchor_line 40 -> 42 (matches the two inserted lines above the viewport).
      assert updated.viewport.top == 42
      assert updated.scroll_ack == 5
      assert updated.scroll_echo_anchor == {42, 0, 0}
    end

    test "stale scroll_snapshot after buffer clear triggers Window.force_scroll_resync" do
      {state, buffer} = build_state(lines_doc(40), width: 40, height: 10)
      win_id = state.workspace.windows.active
      snap0 = BufferProcess.render_snapshot(buffer, 0, 0)

      # Replace buffer content past @max_described_bytes (262_144), forcing ChangeLog.clear.
      padding = String.duplicate("x", 80)
      replacement = Enum.map_join(0..4000, "\n", &"replaced #{&1} #{padding}")
      :ok = BufferProcess.replace_content(buffer, replacement, :user)

      assert {:stale, _} = BufferProcess.scroll_snapshot(buffer, 20, snap0.change_sequence, 0, 0)

      win0 = state.workspace.windows.map[win_id]
      auth_before = Window.authoritative_scroll_seq(win0)

      stale_batch = %ScrollBatch{
        window_id: win_id,
        anchored?: true,
        delta_rows: 4,
        direction: :down,
        seq: 19,
        anchor_line: 25,
        anchor_offset: 0,
        buffer_sequence: snap0.change_sequence,
        authoritative_scroll_seq: auth_before,
        fold_generation: win0.fold_generation,
        content_epoch: Window.content_epoch(win0)
      }

      after_batch = Mouse.handle_scroll_batch(state, stale_batch)
      updated = after_batch.workspace.windows.map[win_id]

      assert updated.viewport.top == win0.viewport.top
      assert updated.scroll_ack == 19
      assert updated.scroll_echo_anchor == nil
      assert Window.authoritative_scroll_seq(updated) == editor_jump_from(auth_before)
    end
  end

  describe "Window.apply_buffer_edit (#4548 TextStays & EOF contraction)" do
    test "shifts viewport, detach cursor, echo anchor, and jump target with empty folds and clamps EOF" do
      buffer = start_supervised!({BufferProcess, content: lines_doc(10)}, id: :fp_edit_buf)
      vp = Viewport.put_top(Viewport.new(8, 40), 5)

      win = %Window{
        Window.new(1, buffer, 8, 40)
        | viewport: vp,
          scroll_detach_cursor: {6, 2},
          scroll_echo_anchor: {5, 0, 0},
          last_jump_pos: {7, 0}
      }

      ins = EditDelta.insertion(0, {1, 0}, "inserted\n", {2, 0})
      shifted = Window.apply_buffer_edit(win, ins, :reveal, nil, {9, 10})
      assert shifted.viewport.top == 6
      assert shifted.scroll_detach_cursor == {7, 2}
      assert shifted.scroll_echo_anchor == {6, 0, 0}
      assert shifted.last_jump_pos == {8, 0}

      # Deleting trailing lines past the current top clamps top cleanly to new last text line.
      eof_win = %Window{
        Window.new(1, buffer, 8, 40)
        | viewport: Viewport.put_top(Viewport.new(8, 40), 9),
          scroll_echo_anchor: {9, 0, 0}
      }

      del = EditDelta.deletion(0, 10, {7, 0}, {9, 6})
      clamped = Window.apply_buffer_edit(eof_win, del, :reveal, nil, {9, 7})
      assert clamped.viewport.top == 7
      assert clamped.scroll_echo_anchor == {7, 0, 0}

      # Single-line EOF contraction (`"a\nb"` -> `"a\n"`, bounds `{1, 0}`) must NOT short-circuit.
      single_eof_win = %Window{
        Window.new(1, buffer, 8, 40)
        | viewport: Viewport.put_top(Viewport.new(8, 40), 1),
          scroll_echo_anchor: {1, 0, 0}
      }

      single_del = EditDelta.replacement(2, 3, {1, 0}, {1, 1}, "", {1, 0})
      single_clamped = Window.apply_buffer_edit(single_eof_win, single_del, :reveal, nil, {1, 0})
      assert single_clamped.viewport.top == 0
      assert single_clamped.scroll_echo_anchor == {0, 0, 0}

      # Untracked replacement (`delta == nil, shift == nil`) clamps anchors and increments auth seq.
      auth_before = Window.authoritative_scroll_seq(eof_win)
      replaced = Window.apply_buffer_edit(eof_win, nil, :reveal, nil, {9, 4})
      assert replaced.viewport.top == 4
      assert replaced.scroll_echo_anchor == nil
      assert Window.authoritative_scroll_seq(replaced) == editor_jump_from(auth_before)
    end

    test "scroll_snapshot clamps rebased anchor to Lines.last_text_line rather than trailing empty line" do
      buffer = start_supervised!({BufferProcess, content: "a\nb\nc"}, id: :fp_last_text_buf)
      snap0 = BufferProcess.render_snapshot(buffer, 0, 0)
      # Delete "c" leaving "a\nb\n" (line_count = 3, last_text_line = 1).
      :ok = BufferProcess.apply_edit(buffer, 2, 0, 2, 1, "", :user)

      assert {:ok, 1, _snap} =
               BufferProcess.scroll_snapshot(buffer, 2, snap0.change_sequence, 0, 0)
    end
  end

  describe "WindowCache.settle_scroll_seq (#5650)" do
    test "uses per-delta bounds so multi-edit trailing-newline toggles clamp without false scroll_seq bumps" do
      # Baseline settled on line 1 in `"a\nb"` at sequence 10.
      cache =
        WindowCache.reset()
        |> WindowCache.settle_scroll_seq({1, 0, 0}, nil, 0, change_sequence: 10)

      # Edit 1 (seq 11): `"a\nb"` -> `"a\n"` (old_last=1, new_last=0, net=0) clamps anchor 1 -> 0.
      # Edit 2 (seq 12): `"a\n"` -> `"a\nc"` (old_last=0, new_last=1, net=0) leaves anchor at 0.
      del_b = EditDelta.replacement(2, 3, {1, 0}, {1, 1}, "", {1, 0})
      add_c = EditDelta.replacement(2, 2, {1, 0}, {1, 0}, "c", {1, 1})

      consumed = %RendererConsume{
        version: 3,
        line_count: 2,
        change_sequence: 12,
        changes: {:ok, [del_b, add_c]},
        bounded_deltas: [{del_b, 1, 0, :user}, {add_c, 0, 1, :user}],
        snapshot: nil,
        review_lease: nil,
        review_damage: :reset_required,
        review_observation: :unavailable
      }

      history = EditHistory.new(10) |> EditHistory.record(consumed)

      settled =
        WindowCache.settle_scroll_seq(
          cache,
          {0, 0, 0},
          nil,
          0,
          change_sequence: 12,
          edit_history: history,
          last_text_line: 1
        )

      assert WindowCache.scroll_seq(settled) == 0
    end

    test "rebases baseline across edits, fold toggles above view, and narrow-to-wide wrap shrink without bumping scroll_seq" do
      cache =
        WindowCache.reset()
        |> WindowCache.settle_scroll_seq({20, 1, 0}, nil, 0, change_sequence: 10)

      assert WindowCache.scroll_seq(cache) == 0

      # 1. Insert 2 lines at line 0: anchor shifts 20 -> 22, sequence 10 -> 11, no scroll_seq bump.
      delta = EditDelta.insertion(0, {0, 0}, "a\nb\n", {2, 0})

      consumed = %RendererConsume{
        version: 2,
        line_count: 30,
        change_sequence: 11,
        changes: {:ok, [delta]},
        bounded_deltas: [{delta, nil, nil, :user}],
        snapshot: nil,
        review_lease: nil,
        review_damage: :reset_required,
        review_observation: :unavailable
      }

      history =
        EditHistory.new(10)
        |> EditHistory.record(consumed)

      cache =
        WindowCache.settle_scroll_seq(
          cache,
          {22, 1, 0},
          nil,
          0,
          change_sequence: 11,
          edit_history: history
        )

      assert WindowCache.scroll_seq(cache) == 0

      # 2. Close a fold above the view (lines 2..5): display anchor moves from 22 -> 19, source line stays 22.
      fold_map = FoldMap.new() |> FoldMap.fold(FoldRange.new!(2, 5))

      cache =
        WindowCache.settle_scroll_seq(
          cache,
          {19, 1, 0},
          nil,
          0,
          fold_map: fold_map,
          change_sequence: 11
        )

      assert WindowCache.scroll_seq(cache) == 0

      # 3. Widening window in wrap mode clamps off=1 -> 0 when line 22 now fits on 1 row.
      cache =
        WindowCache.settle_scroll_seq(
          cache,
          {22, 0, 0},
          nil,
          0,
          wrap_on: true,
          change_sequence: 11,
          max_anchor_offset: fn _line -> 0 end
        )

      assert WindowCache.scroll_seq(cache) == 0
    end

    test "observe_render updates authoritative_scroll_seq when cursor-follow re-anchors cleanly" do
      buffer = start_supervised!({BufferProcess, content: lines_doc(30)}, id: :fp_obs_buf)
      win = Window.new(1, buffer, 10, 40)
      assert Window.authoritative_scroll_seq(win) == 0

      observed =
        Window.observe_render(win, Viewport.put_top(win.viewport, 15), 1, {:reanchored, 1})

      assert Window.authoritative_scroll_seq(observed) == 1
      assert observed.scroll_echo_anchor == nil
    end
  end

  describe "5760-edit-double-shifts (EditAppliedOnce)" do
    test "delayed BufferChangedEvent does not double-shift after synchronous wheel seek" do
      {state, buffer} = build_state(lines_doc(80), width: 40, height: 10)
      win_id = state.workspace.windows.active
      snap0 = BufferProcess.render_snapshot(buffer, 0, 0)
      assert state.workspace.windows.map[win_id].anchor_sequence == snap0.change_sequence

      # User edit inserts 3 lines above viewport on BufferProcess before BufferChangedEvent reaches Editor.
      :ok = BufferProcess.move_to(buffer, {0, 0})
      :ok = BufferProcess.apply_edit(buffer, 0, 0, 0, 0, "a\nb\nc\n", :user)
      snap1 = BufferProcess.render_snapshot(buffer, 0, 0)
      assert snap1.change_sequence == snap0.change_sequence + 1

      # Pre-edit wheel seeks line 25 (from seq0); BEAM syncs unseen edit first -> line 28, detach {3, 0}.
      win_with_jump = %{
        state.workspace.windows.map[win_id]
        | viewport: Viewport.put_top(state.workspace.windows.map[win_id].viewport, 20),
          last_jump_pos: {15, 0}
      }

      state = %{
        state
        | workspace: SessionState.replace_window(state.workspace, win_id, win_with_jump)
      }

      batch = %ScrollBatch{
        window_id: win_id,
        anchored?: true,
        delta_rows: 5,
        direction: :down,
        seq: 1,
        anchor_line: 25,
        anchor_offset: 0,
        buffer_sequence: snap0.change_sequence,
        authoritative_scroll_seq: Window.authoritative_scroll_seq(win_with_jump),
        fold_generation: win_with_jump.fold_generation,
        content_epoch: Window.content_epoch(win_with_jump)
      }

      after_wheel = Mouse.handle_scroll_batch(state, batch)
      wheeled_win = after_wheel.workspace.windows.map[win_id]
      assert wheeled_win.viewport.top == 28
      assert wheeled_win.scroll_detach_cursor == {3, 0}
      assert wheeled_win.last_jump_pos == {18, 0}
      assert wheeled_win.anchor_sequence == snap1.change_sequence

      # Delayed BufferChangedEvent for that same edit arrives afterward and must not shift again.
      delta = EditDelta.insertion(0, {0, 0}, "a\nb\nc\n", {3, 0})

      event = %BufferChangedEvent{
        buffer: buffer,
        delta: delta,
        source: :user,
        version: snap1.version,
        sequence: snap1.change_sequence,
        old_last_text_line: 79,
        new_last_text_line: 82
      }

      {after_event_windows, moved?} =
        Windows.apply_buffer_change(after_wheel.workspace.windows, event)

      refute moved?
      final_win = after_event_windows.map[win_id]
      assert final_win.viewport.top == 28
      assert final_win.scroll_echo_anchor == {28, 0, 0}
      assert final_win.scroll_detach_cursor == {3, 0}
      assert final_win.last_jump_pos == {18, 0}
    end

    test "RenderPipeline steps unseen edits once before fitting and delays BufferChangedEvent without double-shifting inactive pane" do
      {state, buffer} = build_state(lines_doc(80), width: 40, height: 10)
      win1_id = state.workspace.windows.active
      snap0 = BufferProcess.render_snapshot(buffer, 0, 0)

      # Add a second inactive split window showing the same buffer at top = 30, cursor = {35, 0}.
      {win2_id, windows} = Windows.allocate_id(state.workspace.windows)
      {:ok, tree} = WindowTree.split(windows.tree, win1_id, :vertical, win2_id)

      win1 = %{
        windows.map[win1_id]
        | viewport: Viewport.put_top(windows.map[win1_id].viewport, 20),
          scroll_detach_cursor: {10, 0},
          anchor_sequence: snap0.change_sequence
      }

      win2 = %{
        Window.new(win2_id, buffer, 10, 40, {35, 0})
        | viewport: Viewport.put_top(Viewport.new(10, 40), 30),
          cursor_sequence: snap0.change_sequence,
          anchor_sequence: snap0.change_sequence
      }

      windows =
        windows
        |> Windows.set_tree(tree)
        |> Windows.replace_window(win1_id, win1)
        |> Windows.add_window(win2)

      state = %{state | workspace: SessionState.set_windows(state.workspace, windows)}

      # BufferProcess mutates 2 lines at top BEFORE BufferChangedEvent reaches MingaEditor
      # (cursor shifts {10, 0} -> {12, 0}, staying equal to shifted scroll_detach_cursor).
      :ok = BufferProcess.apply_edits(buffer, [{{0, 0}, {0, 0}, "x1\n"}])
      snap1 = BufferProcess.render_snapshot(buffer, 0, 0)
      :ok = BufferProcess.apply_edits(buffer, [{{0, 0}, {0, 0}, "x2\n"}])
      :ok = BufferProcess.move_to(buffer, {12, 0})
      snap2 = BufferProcess.render_snapshot(buffer, 0, 0)

      # Run renderer preparation and prefetch before BufferChangedEvent delivery.
      {state, revision} = EditorState.submit_render_intent(state)
      renderer_state = RendererState.new([])
      intent_top = MingaEditor.RenderPipeline.Intent.from_editor_state(state, revision)
      {renderer_state, pipeline_input} = BufferChanges.prepare(renderer_state, intent_top)
      assert Map.has_key?(renderer_state.edit_histories, buffer)

      pipeline_input =
        pipeline_input
        |> Layout.put()
        |> then(fn inp ->
          {scrolls, updated_inp} = BufferPrefetch.prefetch_scrolls(inp, Layout.get(inp))
          assert scrolls[win1_id].window.viewport.top == 22
          assert scrolls[win1_id].window.scroll_detach_cursor == {12, 0}
          assert scrolls[win2_id].window.viewport.top == 32
          assert scrolls[win2_id].window.cursor == {37, 0}
          updated_inp
        end)

      # Deliver the full pipeline output via RenderReceipt + Observe.
      output = RenderPipeline.run(pipeline_input)
      receipt = RenderReceipt.from_output(output, 1, 0, revision)

      window_anchors =
        Map.new(state.workspace.windows.map, fn {id, w} -> {id, w.anchor_sequence} end)

      revisions = RenderReceipt.read_buffer_revisions(receipt, window_anchors)
      {after_obs, :applied} = EditorState.integrate_renderer_receipt(state, receipt, revisions)

      assert after_obs.workspace.windows.map[win1_id].anchor_sequence == snap2.change_sequence
      assert after_obs.workspace.windows.map[win2_id].viewport.top == 32
      assert after_obs.workspace.windows.map[win2_id].cursor == {37, 0}
      assert after_obs.workspace.windows.map[win2_id].anchor_sequence == snap2.change_sequence

      # Now deliver BOTH delayed BufferChangedEvents: neither window may double-shift.
      delta1 = EditDelta.insertion(0, {0, 0}, "x1\n", {1, 0})
      delta2 = EditDelta.insertion(0, {0, 0}, "x2\n", {1, 0})

      event1 = %BufferChangedEvent{
        buffer: buffer,
        delta: delta1,
        source: :user,
        version: snap1.version,
        sequence: snap1.change_sequence,
        old_last_text_line: 79,
        new_last_text_line: 80
      }

      event2 = %BufferChangedEvent{
        buffer: buffer,
        delta: delta2,
        source: :user,
        version: snap2.version,
        sequence: snap2.change_sequence,
        old_last_text_line: 80,
        new_last_text_line: 81
      }

      {after_ev1, moved1?} = Windows.apply_buffer_change(after_obs.workspace.windows, event1)
      {after_ev2, moved2?} = Windows.apply_buffer_change(after_ev1, event2)

      refute moved1?
      refute moved2?

      assert after_ev2.map[win1_id].viewport.top ==
               after_obs.workspace.windows.map[win1_id].viewport.top

      assert after_ev2.map[win2_id].viewport.top == 32
      assert after_ev2.map[win2_id].cursor == {37, 0}
    end
  end

  test "renderer catch-up grows the LSP-edited fold and reveals the user-edited fold" do
    {state, buffer} = build_state(lines_doc(80), width: 40, height: 24)
    windows = state.workspace.windows
    id = windows.active

    window =
      windows
      |> Windows.active_struct()
      |> Window.sync_anchor_sequence(0)
      |> Window.fold_all([FoldRange.new!(10, 19), FoldRange.new!(30, 39)])

    # The cursor has moved since scrolling away, so this frame reanchors and may be rebased on receipt.
    window = %{
      window
      | viewport: Viewport.put_top(window.viewport, 30),
        scroll_detach_cursor: {0, 1}
    }

    windows = Windows.replace_window(windows, id, window)
    state = %{state | workspace: SessionState.set_windows(state.workspace, windows)}

    :ok =
      Minga.Events.subscribe(:buffer_changed, registry: state.extension_surfaces.events_registry)

    :ok = BufferProcess.apply_edit(buffer, 15, 0, 15, 0, "external\n", {:lsp, :test})
    :ok = BufferProcess.apply_edit(buffer, 36, 0, 36, 0, "typed\n", :user)
    :ok = BufferProcess.move_to(buffer, {0, 0})

    {state, revision} = EditorState.submit_render_intent(state)
    intent = MingaEditor.RenderPipeline.Intent.from_editor_state(state, revision)
    {_renderer, input} = BufferChanges.prepare(RendererState.new([]), intent)
    output = RenderPipeline.run(input)
    receipt = RenderReceipt.from_output(output, 1, 0, revision)
    expected = [FoldRange.new!(10, 20)]

    assert output.windows.map[id].fold_map.folds == expected
    assert receipt.window_observations[id].cursor_follow_reanchored?

    # An edit the frame did not see still has to grow the fold when installing its receipt.
    :ok = BufferProcess.apply_edit(buffer, 16, 0, 16, 0, "external again\n", {:lsp, :test})
    :ok = BufferProcess.move_to(buffer, {0, 0})
    revisions = RenderReceipt.read_buffer_revisions(receipt, %{id => window.anchor_sequence})
    {state, :applied} = EditorState.integrate_renderer_receipt(state, receipt, revisions)
    after_receipt = [FoldRange.new!(10, 21)]
    assert state.workspace.windows.map[id].fold_map.folds == after_receipt

    assert_receive {:minga_event, :buffer_changed,
                    %BufferChangedEvent{buffer: ^buffer, source: {:lsp, :test}} = external}

    assert_receive {:minga_event, :buffer_changed,
                    %BufferChangedEvent{buffer: ^buffer, source: :user} = user}

    assert_receive {:minga_event, :buffer_changed,
                    %BufferChangedEvent{buffer: ^buffer, source: {:lsp, :test}} = later_external}

    {windows, _moved?} = Windows.apply_buffer_change(state.workspace.windows, external)
    {windows, _moved?} = Windows.apply_buffer_change(windows, user)
    {windows, _moved?} = Windows.apply_buffer_change(windows, later_external)

    assert windows.map[id].fold_map.folds == after_receipt
  end

  describe "5760-reattach-clobbers-wheel (NoBackstep & Observe rebase)" do
    defp render_reanchored_receipt(state, revision) do
      renderer_state = RendererState.new([])
      intent = MingaEditor.RenderPipeline.Intent.from_editor_state(state, revision)
      {_renderer_state, pipeline_input} = BufferChanges.prepare(renderer_state, intent)
      output = RenderPipeline.run(pipeline_input)
      {output, RenderReceipt.from_output(output, 1, 0, revision)}
    end

    test "newer wheel post-reanchor preserves wheel anchors when stale reanchor receipt arrives" do
      {state, buffer} = build_state(lines_doc(80), width: 40, height: 10)
      win_id = state.workspace.windows.active
      :ok = BufferProcess.move_to(buffer, {0, 1})

      # Simulate cursor having moved after wheel detachment at {0, 0} while view sat at line 20.
      detached_win = %{
        state.workspace.windows.map[win_id]
        | viewport: Viewport.put_top(state.workspace.windows.map[win_id].viewport, 20),
          scroll_detach_cursor: {0, 0}
      }

      state = %{
        state
        | workspace: SessionState.replace_window(state.workspace, win_id, detached_win)
      }

      {_output, receipt} = render_reanchored_receipt(state, 1)
      obs = receipt.window_observations[win_id]
      assert obs.cursor_follow_reanchored?
      assert obs.authoritative_scroll_seq == 1
      assert obs.wheel_gen == 0

      # User scrolled down AFTER seeing that reanchored frame (msg.a == 1 >= obs.auth).
      win_pre_wheel = %{
        state.workspace.windows.map[win_id]
        | viewport: obs.viewport,
          authoritative_scroll_seq: 1,
          scroll_detach_cursor: nil
      }

      state_pre_wheel = %{
        state
        | workspace: SessionState.replace_window(state.workspace, win_id, win_pre_wheel)
      }

      snap_cur = BufferProcess.render_snapshot(buffer, 0, 0)

      batch = %ScrollBatch{
        window_id: win_id,
        anchored?: true,
        delta_rows: 25,
        direction: :down,
        seq: 10,
        anchor_line: 30,
        anchor_offset: 0,
        buffer_sequence: snap_cur.change_sequence,
        authoritative_scroll_seq: 1,
        fold_generation: win_pre_wheel.fold_generation,
        content_epoch: Window.content_epoch(win_pre_wheel)
      }

      after_wheel = Mouse.handle_scroll_batch(state_pre_wheel, batch)
      wheeled_win = after_wheel.workspace.windows.map[win_id]
      assert wheeled_win.viewport.top == 30
      assert wheeled_win.wheel_gen == 1
      assert wheeled_win.last_wheel_auth_seq == 1

      # Direct SessionState.observe_window must NOT overwrite top=30 or clobber detach/echo.
      revisions =
        RenderReceipt.read_buffer_revisions(receipt, %{win_id => wheeled_win.anchor_sequence})

      observed_workspace =
        SessionState.observe_window(after_wheel.workspace, win_id, obs, revisions[buffer])

      final_win = observed_workspace.windows.map[win_id]

      assert final_win.viewport.top == 30
      assert final_win.scroll_detach_cursor == {0, 1}
      assert final_win.scroll_echo_anchor == {30, 0, 0}
      assert final_win.authoritative_scroll_seq == 1
    end

    test "pre-reanchor wheel is fenced when reanchor receipt has newer authoritative_scroll_seq" do
      {state, buffer} = build_state(lines_doc(80), width: 40, height: 10)
      win_id = state.workspace.windows.active
      :ok = BufferProcess.move_to(buffer, {0, 1})

      detached_win = %{
        state.workspace.windows.map[win_id]
        | viewport: Viewport.put_top(state.workspace.windows.map[win_id].viewport, 20),
          scroll_detach_cursor: {0, 0}
      }

      state = %{
        state
        | workspace: SessionState.replace_window(state.workspace, win_id, detached_win)
      }

      {_output, receipt} = render_reanchored_receipt(state, 1)
      obs = receipt.window_observations[win_id]
      assert obs.authoritative_scroll_seq == 1

      # Simulate wheel sent BEFORE client observed auth=1 (msg.a == 0 < obs.auth).
      snap_cur = BufferProcess.render_snapshot(buffer, 0, 0)

      old_batch = %ScrollBatch{
        window_id: win_id,
        anchored?: true,
        delta_rows: 10,
        direction: :down,
        seq: 11,
        anchor_line: 30,
        anchor_offset: 0,
        buffer_sequence: snap_cur.change_sequence,
        authoritative_scroll_seq: 0,
        fold_generation: detached_win.fold_generation,
        content_epoch: Window.content_epoch(detached_win)
      }

      after_wheel = Mouse.handle_scroll_batch(state, old_batch)
      wheeled_win = after_wheel.workspace.windows.map[win_id]
      assert wheeled_win.viewport.top == 30
      assert wheeled_win.last_wheel_auth_seq == 0

      revisions =
        RenderReceipt.read_buffer_revisions(receipt, %{win_id => wheeled_win.anchor_sequence})

      observed_workspace =
        SessionState.observe_window(after_wheel.workspace, win_id, obs, revisions[buffer])

      final_win = observed_workspace.windows.map[win_id]

      assert final_win.viewport.top == 0
      assert final_win.scroll_detach_cursor == nil
      assert final_win.scroll_echo_anchor == nil
      assert final_win.authoritative_scroll_seq == 1
      assert final_win.last_wheel_auth_seq == 1
    end

    test "reanchor receipt arriving after concurrent edit rebases instead of dropping as stale" do
      {state, buffer} = build_state(lines_doc(80), width: 40, height: 10)
      win_id = state.workspace.windows.active
      :ok = BufferProcess.move_to(buffer, {15, 0})

      scrolled_win = %{
        state.workspace.windows.map[win_id]
        | viewport: Viewport.put_top(state.workspace.windows.map[win_id].viewport, 50),
          scroll_detach_cursor: {14, 0},
          last_jump_pos: {15, 0}
      }

      state = %{
        state
        | workspace: SessionState.replace_window(state.workspace, win_id, scrolled_win)
      }

      {state, revision} = EditorState.submit_render_intent(state)
      {_output, receipt} = render_reanchored_receipt(state, revision)
      obs = receipt.window_observations[win_id]
      assert obs.cursor_follow_reanchored?
      pre_edit_top = obs.viewport.top

      # Post-render edit inserts 2 lines above viewport BEFORE Observe runs (cursor shifts {15, 0} -> {17, 0}).
      :ok = BufferProcess.apply_edits(buffer, [{{0, 0}, {0, 0}, "e1\ne2\n"}])
      :ok = BufferProcess.move_to(buffer, {17, 0})
      snap_live = BufferProcess.render_snapshot(buffer, 0, 0)

      revisions =
        RenderReceipt.read_buffer_revisions(receipt, %{win_id => scrolled_win.anchor_sequence})

      {after_obs, :applied} = EditorState.integrate_renderer_receipt(state, receipt, revisions)
      final_win = after_obs.workspace.windows.map[win_id]

      assert final_win.viewport.top == pre_edit_top + 2
      assert final_win.authoritative_scroll_seq == 1
      assert final_win.scroll_detach_cursor == nil
      assert final_win.cursor == {17, 0}
      assert final_win.last_jump_pos == {17, 0}
      assert final_win.anchor_sequence == snap_live.change_sequence
    end

    test "subsequent cursor move supersedes stale reanchor receipt" do
      {state, buffer} = build_state(lines_doc(80), width: 40, height: 10)
      win_id = state.workspace.windows.active
      :ok = BufferProcess.move_to(buffer, {15, 0})

      scrolled_win = %{
        state.workspace.windows.map[win_id]
        | viewport: Viewport.put_top(state.workspace.windows.map[win_id].viewport, 50),
          scroll_detach_cursor: {14, 0}
      }

      state = %{
        state
        | workspace: SessionState.replace_window(state.workspace, win_id, scrolled_win)
      }

      {state, revision} = EditorState.submit_render_intent(state)
      {_output, receipt} = render_reanchored_receipt(state, revision)
      obs = receipt.window_observations[win_id]
      assert obs.cursor_follow_reanchored?

      # User moves cursor before Observe arrives; stale receipt must be superseded.
      :ok = BufferProcess.move_to(buffer, {45, 0})

      revisions =
        RenderReceipt.read_buffer_revisions(receipt, %{win_id => scrolled_win.anchor_sequence})

      observed_workspace =
        SessionState.observe_window(state.workspace, win_id, obs, revisions[buffer])

      assert observed_workspace.windows.map[win_id].viewport.top == 50
      assert observed_workspace.windows.map[win_id].scroll_detach_cursor == {14, 0}
    end

    test "pre-reanchor snapshot keeps renderer rebased lastAnchor when Observe has not run yet" do
      {state, buffer} = build_state(lines_doc(80), width: 40, height: 10)
      win_id = state.workspace.windows.active
      :ok = BufferProcess.move_to(buffer, {0, 1})

      detached_win = %{
        state.workspace.windows.map[win_id]
        | viewport: Viewport.put_top(state.workspace.windows.map[win_id].viewport, 20),
          scroll_detach_cursor: {0, 0}
      }

      state = %{
        state
        | workspace: SessionState.replace_window(state.workspace, win_id, detached_win)
      }

      {state, revision} = EditorState.submit_render_intent(state)

      # Frame 1 reanchors in renderer and commits cache.scroll_seq_last_authoritative = 1 at top = 0.
      renderer_state = RendererState.new([])
      intent1 = MingaEditor.RenderPipeline.Intent.from_editor_state(state, revision)
      {renderer_state, pipeline_input1} = BufferChanges.prepare(renderer_state, intent1)
      output1 = RenderPipeline.run(pipeline_input1)
      renderer_state = BufferChanges.commit(renderer_state, output1, intent1)

      assert WindowCache.last_authoritative_seq(
               renderer_state.resident_windows[win_id].render_cache
             ) == 1

      # Frame 2 submits before Observe commits frame 1 (window still has auth = 0, top = 20).
      intent2 = MingaEditor.RenderPipeline.Intent.from_editor_state(state, revision)
      {_renderer_state, pipeline_input2} = BufferChanges.prepare(renderer_state, intent2)
      pipeline_input2 = Layout.put(pipeline_input2)

      {scrolls2, _inp2} =
        BufferPrefetch.prefetch_scrolls(pipeline_input2, Layout.get(pipeline_input2))

      assert scrolls2[win_id].window.stale_pre_reanchor?
      assert scrolls2[win_id].viewport.top == 0
      assert scrolls2[win_id].window.authoritative_scroll_seq == 1
    end
  end

  describe "5760-switch-accepts-old-wheel (OldFileRejected & PresentationReset)" do
    test "Window.show_buffer resets scroll presentation and advances epochs while rejecting prior buffer wheels" do
      {state, buf_a} = build_state(lines_doc(80), width: 40, height: 10)
      win_id = state.workspace.windows.active
      buf_b = start_supervised!({BufferProcess, content: lines_doc(80)}, id: :fp_switch_buf_b)

      win_a = state.workspace.windows.map[win_id]
      epoch_a = Window.content_epoch(win_a)
      snap_a = BufferProcess.render_snapshot(buf_a, 0, 0)

      detached_a =
        %{
          win_a
          | viewport: Viewport.put_top(win_a.viewport, 25),
            scroll_detach_cursor: {3, 0},
            scroll_echo_anchor: {25, 0, 0},
            scroll_ack: 14,
            last_jump_pos: {12, 0},
            pinned: true
        }

      switched = Window.show_buffer(detached_a, buf_b)
      epoch_b = Window.content_epoch(switched)

      assert epoch_b > epoch_a
      assert switched.viewport.top == 0
      assert switched.viewport.visual_row_offset == 0
      assert switched.scroll_detach_cursor == nil
      assert switched.scroll_echo_anchor == nil
      assert switched.scroll_ack == 0
      assert switched.last_jump_pos == nil
      refute switched.pinned
      assert switched.authoritative_scroll_seq > Window.authoritative_scroll_seq(detached_a)
      assert switched.fold_generation > detached_a.fold_generation

      switched_state = %{
        state
        | workspace:
            state.workspace
            |> SessionState.replace_window(win_id, MingaEditor.WindowSync.attach_window(switched))
      }

      # Stale wheel carrying buf_a's old content_epoch MUST be rejected without mutating buf_b's view.
      old_file_batch = %ScrollBatch{
        window_id: win_id,
        anchored?: true,
        delta_rows: 10,
        direction: :down,
        seq: 44,
        anchor_line: 30,
        anchor_offset: 0,
        buffer_sequence: snap_a.change_sequence,
        authoritative_scroll_seq: Window.authoritative_scroll_seq(switched),
        fold_generation: switched.fold_generation,
        content_epoch: epoch_a
      }

      after_stale = Mouse.handle_scroll_batch(switched_state, old_file_batch)
      after_stale_win = after_stale.workspace.windows.map[win_id]
      assert after_stale_win.viewport.top == 0
      assert after_stale_win.scroll_detach_cursor == nil
      assert after_stale_win.scroll_echo_anchor == nil
      assert after_stale_win.scroll_ack == 44
      assert after_stale_win.wheel_gen == switched.wheel_gen

      # Wheel carrying buf_b's new content_epoch scrolls buf_b normally.
      snap_b = BufferProcess.render_snapshot(buf_b, 0, 0)

      new_file_batch = %ScrollBatch{
        window_id: win_id,
        anchored?: true,
        delta_rows: 10,
        direction: :down,
        seq: 45,
        anchor_line: 15,
        anchor_offset: 0,
        buffer_sequence: snap_b.change_sequence,
        authoritative_scroll_seq: Window.authoritative_scroll_seq(after_stale_win),
        fold_generation: after_stale_win.fold_generation,
        content_epoch: epoch_b
      }

      after_valid = Mouse.handle_scroll_batch(after_stale, new_file_batch)
      after_valid_win = after_valid.workspace.windows.map[win_id]
      assert after_valid_win.viewport.top == 15
      assert after_valid_win.scroll_ack == 45
      assert after_valid_win.scroll_echo_anchor == {15, 0, 0}
      assert after_valid_win.wheel_gen == switched.wheel_gen + 1

      # Switching back A -> B -> A yields a strictly fresh epoch E3 > E2 > E1.
      switched_back = Window.show_buffer(after_valid_win, buf_a)
      assert Window.content_epoch(switched_back) > epoch_b
    end

    test "renderer-side identity reset epoch E2 > E1 is admitted before observation while pre-switch epoch E0 < E1 is rejected" do
      {state, buf_a} = build_state(lines_doc(80), width: 40, height: 10)
      win_id = state.workspace.windows.active
      buf_b = start_supervised!({BufferProcess, content: lines_doc(80)}, id: :fp_reset_epoch_b)

      epoch_a = Window.content_epoch(state.workspace.windows.map[win_id])
      switched = Window.show_buffer(state.workspace.windows.map[win_id], buf_b)
      epoch_b = Window.content_epoch(switched)
      assert epoch_b > epoch_a

      state = %{
        state
        | workspace:
            SessionState.replace_window(
              state.workspace,
              win_id,
              MingaEditor.WindowSync.attach_window(switched)
            )
      }

      # Run RenderPipeline once to hydrate renderer state at epoch_b.
      {state, revision1} = EditorState.submit_render_intent(state)
      renderer_state = RendererState.new([])
      intent1 = MingaEditor.RenderPipeline.Intent.from_editor_state(state, revision1)
      {renderer_state, input1} = BufferChanges.prepare(renderer_state, intent1)
      output1 = RenderPipeline.run(input1)
      receipt1 = RenderReceipt.from_output(output1, 1, 0, revision1)
      {state, :applied} = EditorState.integrate_renderer_receipt(state, receipt1, %{})

      renderer_state =
        update_in(renderer_state.resident_windows[win_id], fn resident ->
          resident
          |> MingaEditor.Renderer.ResidentWindowState.commit_window(output1.windows.map[win_id])
          |> then(&%{&1 | render_cache: WindowCache.mark_identity_reset(&1.render_cache)})
        end)

      {state, revision2} = EditorState.submit_render_intent(state)
      intent2 = MingaEditor.RenderPipeline.Intent.from_editor_state(state, revision2)
      {_renderer_state, input2} = BufferChanges.prepare(renderer_state, intent2)
      output2 = RenderPipeline.run(input2)
      receipt2 = RenderReceipt.from_output(output2, 2, 0, revision2)
      obs2 = receipt2.window_observations[win_id]
      epoch_renderer_reset = obs2.content_epoch

      assert epoch_renderer_reset > epoch_b
      assert Window.accepted_content_epoch(state.workspace.windows.map[win_id]) == epoch_b

      # A live wheel stamped with the newer renderer-reset epoch E2 must scroll cleanly.
      snap_b = BufferProcess.render_snapshot(buf_b, 0, 0)

      live_reset_batch = %ScrollBatch{
        window_id: win_id,
        anchored?: true,
        delta_rows: 10,
        direction: :down,
        seq: 50,
        anchor_line: 15,
        anchor_offset: 0,
        buffer_sequence: snap_b.change_sequence,
        authoritative_scroll_seq:
          Window.authoritative_scroll_seq(state.workspace.windows.map[win_id]),
        fold_generation: state.workspace.windows.map[win_id].fold_generation,
        content_epoch: epoch_renderer_reset
      }

      after_live = Mouse.handle_scroll_batch(state, live_reset_batch)
      after_live_win = after_live.workspace.windows.map[win_id]
      assert after_live_win.viewport.top == 15
      assert after_live_win.scroll_ack == 50

      # A delayed pre-switch wheel from buf_a (epoch_a < epoch_b) must still be rejected.
      snap_a = BufferProcess.render_snapshot(buf_a, 0, 0)

      stale_a_batch = %ScrollBatch{
        window_id: win_id,
        anchored?: true,
        delta_rows: 10,
        direction: :down,
        seq: 51,
        anchor_line: 30,
        anchor_offset: 0,
        buffer_sequence: snap_a.change_sequence,
        authoritative_scroll_seq: Window.authoritative_scroll_seq(after_live_win),
        fold_generation: after_live_win.fold_generation,
        content_epoch: epoch_a
      }

      after_stale = Mouse.handle_scroll_batch(after_live, stale_a_batch)
      assert after_stale.workspace.windows.map[win_id].viewport.top == 15
      assert after_stale.workspace.windows.map[win_id].scroll_ack == 51
    end
  end

  describe "anchors_shift? multi-line replacement & BufferRegistry activation sync" do
    test "multi-line same-net-line replacement shifts anchors and resets visual_row_offset and jump col" do
      {state, _buf} = build_state(lines_doc(30), width: 40, height: 10)
      win_id = state.workspace.windows.active
      win = state.workspace.windows.map[win_id]

      win = %{
        win
        | viewport: %{Viewport.put_top(win.viewport, 4) | visual_row_offset: 2},
          scroll_echo_anchor: {4, 2, 0},
          last_jump_pos: {4, 7}
      }

      delta = EditDelta.replacement(20, 45, {3, 0}, {5, 10}, "r3\nr4\nr5", {5, 5})
      updated = Window.apply_buffer_change(win, delta, :move, nil, {29, 29}, 1)

      assert updated.viewport.top == 4
      assert updated.viewport.visual_row_offset == 0
      assert updated.scroll_echo_anchor == {4, 0, 0}
      assert updated.last_jump_pos == {4, 0}
      assert updated.anchor_sequence == 1
    end

    test "BufferRegistry add_buffer and retire_dead_buffer populate anchor_sequence and prevent double shifts" do
      {state, buf_a} = build_state(lines_doc(40), width: 40, height: 10)
      win_id = state.workspace.windows.active

      buf_b = start_supervised!({BufferProcess, content: lines_doc(40)}, id: :fp_reg_buf_b)
      :ok = BufferProcess.apply_edits(buf_b, [{{0, 0}, {0, 0}, "b1\n"}])
      snap_b1 = BufferProcess.render_snapshot(buf_b, 0, 0)
      :ok = BufferProcess.apply_edits(buf_b, [{{0, 0}, {0, 0}, "b2\n"}])
      snap_b2 = BufferProcess.render_snapshot(buf_b, 0, 0)

      state_b = BufferRegistry.add_buffer(state, buf_b)
      win_b = state_b.workspace.windows.map[win_id]

      assert win_b.content == {:buffer, buf_b}
      assert win_b.anchor_sequence == snap_b2.change_sequence
      assert win_b.cursor_sequence == snap_b2.change_sequence

      # Pre-switch delayed BufferChangedEvents for buf_b must be skipped without shifting.
      win_b_scrolled = %{win_b | viewport: Viewport.put_top(win_b.viewport, 10)}

      windows =
        Windows.replace_window(state_b.workspace.windows, win_id, win_b_scrolled)

      pre_switch_event = %BufferChangedEvent{
        buffer: buf_b,
        delta: EditDelta.insertion(0, {0, 0}, "b1\n", {1, 0}),
        source: :user,
        version: snap_b1.version,
        sequence: snap_b1.change_sequence,
        old_last_text_line: 39,
        new_last_text_line: 40
      }

      {after_delayed, moved?} = Windows.apply_buffer_change(windows, pre_switch_event)
      refute moved?
      assert after_delayed.map[win_id].viewport.top == 10

      # Edit buf_a in background, then retire buf_b so buf_a becomes active again synced to buf_a's live sequence.
      :ok = BufferProcess.apply_edits(buf_a, [{{0, 0}, {0, 0}, "a1\n"}])
      snap_a1 = BufferProcess.render_snapshot(buf_a, 0, 0)
      retired_state = BufferRegistry.retire_dead_buffer(state_b, buf_b)
      win_a = retired_state.workspace.windows.map[win_id]

      assert win_a.content == {:buffer, buf_a}
      assert win_a.anchor_sequence == snap_a1.change_sequence
      assert win_a.cursor_sequence == snap_a1.change_sequence
    end

    test "observe_observation with snapshot_applied?: false still fences stale observations and preserves newer wheels" do
      {state, buffer} = build_state(lines_doc(80), width: 40, height: 10)
      win_id = state.workspace.windows.active
      snap = BufferProcess.render_snapshot(buffer, 0, 0)
      base_win = state.workspace.windows.map[win_id]

      wheeled_win =
        base_win
        |> Window.set_viewport(Viewport.put_top(base_win.viewport, 25))
        |> Window.mark_scroll_echo()
        |> Window.record_scroll_event(1_000, {0, 0}, 0)

      stale_bare_obs = %WindowObservation{
        buffer: buffer,
        buffer_version: snap.version,
        buffer_sequence: snap.change_sequence,
        revision_handle: make_ref(),
        viewport: Viewport.put_top(base_win.viewport, 0),
        authoritative_scroll_seq: 0,
        wheel_gen: 0,
        snapshot_applied?: false
      }

      assert {:ok, preserved, false} =
               Window.observe_observation(
                 wheeled_win,
                 stale_bare_obs,
                 nil,
                 {[], nil},
                 {[], nil},
                 {snap.change_sequence, true}
               )

      assert preserved.viewport.top == 25
      assert preserved.scroll_detach_cursor == {0, 0}

      jumped_win = Window.mark_authoritative_scroll(wheeled_win)

      assert :superseded =
               Window.observe_observation(
                 jumped_win,
                 stale_bare_obs,
                 nil,
                 {[], nil},
                 {[], nil},
                 {snap.change_sequence, true}
               )
    end
  end

  describe "one authoritative scroll token, two writers (#5873)" do
    # The renderer's half of the race: render one frame from the editor's
    # current state and commit it as an acknowledged frame would be.
    defp render_frame(renderer_state, state) do
      revision = state.render.render_correlation.latest_intent_revision
      intent = MingaEditor.RenderPipeline.Intent.from_editor_state(state, revision)
      {renderer_state, input} = BufferChanges.prepare(renderer_state, intent)
      output = RenderPipeline.run(input)
      renderer_state = BufferChanges.commit(renderer_state, output, intent)
      {renderer_state, output, RenderReceipt.from_output(output, revision, 0, revision)}
    end

    defp frame_token(output, win_id), do: output.windows.map[win_id].authoritative_scroll_seq
    defp frame_top(output, win_id), do: output.windows.map[win_id].viewport.top

    # The view sits at line 20, held there by a wheel detachment at {0, 0}, and
    # the cursor has moved to {0, 1}, so the next frame follows the cursor and
    # the renderer re-anchors, issuing authoritative sequence 1.
    defp detached_state(line_count) do
      {state, buffer} = build_state(lines_doc(line_count), width: 40, height: 10)
      win_id = state.workspace.windows.active
      :ok = BufferProcess.move_to(buffer, {0, 1})
      window = state.workspace.windows.map[win_id]

      detached = %{
        window
        | viewport: Viewport.put_top(window.viewport, 20),
          scroll_detach_cursor: {0, 0}
      }

      state = %{state | workspace: SessionState.replace_window(state.workspace, win_id, detached)}
      {state, _revision} = EditorState.submit_render_intent(state)
      {state, buffer, win_id}
    end

    defp wheel(state, buffer, win_id, seq, anchor_line, token) do
      window = state.workspace.windows.map[win_id]

      %ScrollBatch{
        window_id: win_id,
        anchored?: true,
        delta_rows: 3,
        direction: :down,
        seq: seq,
        anchor_line: anchor_line,
        anchor_offset: 0,
        buffer_sequence: BufferProcess.render_snapshot(buffer, 0, 0).change_sequence,
        authoritative_scroll_seq: token,
        fold_generation: window.fold_generation,
        content_epoch: Window.content_epoch(window)
      }
    end

    defp run_command(state, command) do
      case MingaEditor.Commands.execute(state, command) do
        {state, _action} -> state
        state -> state
      end
    end

    test "a wheel the frontend sent before a jump is not applied when the renderer issued the same number" do
      {state, buffer, win_id} = detached_state(200)

      {_renderer, frame_a, _receipt_a} = render_frame(RendererState.new([]), state)
      assert frame_token(frame_a, win_id) == 1

      # Before frame A's receipt is handled, the user pages down.
      state = run_command(state, :half_page_down)
      jumped = state.workspace.windows.map[win_id]
      # The editor's bump is above the token the renderer already issued.
      assert Window.authoritative_scroll_seq(jumped) > frame_token(frame_a, win_id)

      # The frontend has shown frame A but not the jump, so its wheel carries A's token.
      batch =
        wheel(state, buffer, win_id, 7, jumped.viewport.top + 40, frame_token(frame_a, win_id))

      after_wheel = Mouse.handle_scroll_batch(state, batch)
      final = after_wheel.workspace.windows.map[win_id]

      assert final.scroll_ack == 7
      assert final.viewport.top == jumped.viewport.top
    end

    test "the token sent to the frontend does not go backwards after a re-anchor receipt is superseded" do
      {state, buffer, win_id} = detached_state(200)
      {renderer, frame_a, receipt_a} = render_frame(RendererState.new([]), state)
      assert frame_token(frame_a, win_id) == 1

      # A wheel stamped with frame A's token reaches the editor before A's receipt,
      # and the intent it submits makes that receipt stale.
      state = Mouse.handle_scroll_batch(state, wheel(state, buffer, win_id, 1, 10, 1))
      revisions = RenderReceipt.read_buffer_revisions(receipt_a, %{})

      assert {_state, {:stale, :superseded_intent}} =
               EditorState.integrate_renderer_receipt(state, receipt_a, revisions)

      {_renderer, frame_b, _receipt_b} = render_frame(renderer, state)
      assert frame_token(frame_b, win_id) >= frame_token(frame_a, win_id)
    end

    test "a wheel scroll after a superseded re-anchor receipt is not pulled back" do
      {state, buffer, win_id} = detached_state(200)
      {renderer, frame_a, _receipt_a} = render_frame(RendererState.new([]), state)

      state =
        Mouse.handle_scroll_batch(
          state,
          wheel(state, buffer, win_id, 1, 10, frame_token(frame_a, win_id))
        )

      {renderer, frame_b, _receipt_b} = render_frame(renderer, state)
      assert frame_top(frame_b, win_id) == 10

      # The frontend stamps its next wheel with the token frame B carried.
      state =
        Mouse.handle_scroll_batch(
          state,
          wheel(state, buffer, win_id, 2, 30, frame_token(frame_b, win_id))
        )

      assert state.workspace.windows.map[win_id].viewport.top == 30

      {_renderer, frame_c, _receipt_c} = render_frame(renderer, state)
      assert frame_top(frame_c, win_id) == 30
    end

    test "a second cursor move made before the first re-anchor receipt is handled is followed" do
      {state, buffer} = build_state(lines_doc(200), width: 40, height: 10)
      win_id = state.workspace.windows.active

      :ok = BufferProcess.move_to(buffer, {60, 0})
      {state, _revision} = EditorState.submit_render_intent(state)
      {renderer, frame_a, _receipt_a} = render_frame(RendererState.new([]), state)
      assert frame_token(frame_a, win_id) == 1
      top_a = frame_top(frame_a, win_id)
      assert top_a > 0

      # The second motion runs on editor state that has not seen frame A's receipt.
      :ok = BufferProcess.move_to(buffer, {110, 0})
      {state, _revision} = EditorState.submit_render_intent(state)
      {_renderer, frame_b, _receipt_b} = render_frame(renderer, state)

      rendered = frame_b.windows.map[win_id]
      assert rendered.viewport.top <= 110
      assert 110 < rendered.viewport.top + rendered.viewport.rows
    end

    test "a pre-reanchor wheel stays fenced after a renderer-side identity reset" do
      {state, buffer, win_id} = detached_state(200)
      {renderer, frame_a, _receipt_a} = render_frame(RendererState.new([]), state)
      assert frame_token(frame_a, win_id) == 1
      assert frame_top(frame_a, win_id) == 0

      # A theme change or frame recovery resets the renderer's frontend state.
      renderer = RendererState.reset_frontend(renderer, 2, :reset_required)

      # A wheel the frontend sent before it saw frame A still carries token 0.
      state = Mouse.handle_scroll_batch(state, wheel(state, buffer, win_id, 1, 30, 0))
      assert state.workspace.windows.map[win_id].viewport.top == 30

      {_renderer, frame_b, _receipt_b} = render_frame(renderer, state)
      assert frame_top(frame_b, win_id) == 0
      assert frame_b.windows.map[win_id].stale_pre_reanchor?
    end

    test "a pre-reanchor wheel that survives a resize reaches the frontend as a renderer move" do
      {state, buffer, win_id} = detached_state(200)
      {renderer, frame_a, _receipt_a} = render_frame(RendererState.new([]), state)
      assert frame_top(frame_a, win_id) == 0
      seq_a = RenderWindow.scroll_seq(frame_a.windows.map[win_id])

      # A wheel the frontend sent before it saw frame A still carries token 0, and the editor applies it.
      state = Mouse.handle_scroll_batch(state, wheel(state, buffer, win_id, 1, 30, 0))
      window = state.workspace.windows.map[win_id]
      assert window.viewport.top == 30

      # The pane's geometry changes before frame A's receipt is handled, so this is not the stale frame.
      resized = %{window | geometry_gen: window.geometry_gen + 1}
      state = %{state | workspace: SessionState.replace_window(state.workspace, win_id, resized)}
      {state, _revision} = EditorState.submit_render_intent(state)

      {_renderer, frame_b, receipt_b} = render_frame(renderer, state)
      rendered = frame_b.windows.map[win_id]
      refute rendered.stale_pre_reanchor?
      assert rendered.viewport.top == 30

      # The frontend last drew the re-anchored view, so line 30 must arrive as a move, not its own echo.
      assert RenderWindow.scroll_seq(rendered) > seq_a

      # The move has a token of its own, so a wheel the frontend sent while it still showed frame A cannot undo it.
      token_a = frame_token(frame_a, win_id)
      assert frame_token(frame_b, win_id) > token_a

      anchors = %{win_id => state.workspace.windows.map[win_id].anchor_sequence}
      revisions = RenderReceipt.read_buffer_revisions(receipt_b, anchors)
      {state, :applied} = EditorState.integrate_renderer_receipt(state, receipt_b, revisions)
      assert state.workspace.windows.map[win_id].viewport.top == 30

      state = Mouse.handle_scroll_batch(state, wheel(state, buffer, win_id, 2, 3, token_a))
      after_wheel = state.workspace.windows.map[win_id]
      assert after_wheel.viewport.top == 30
      assert after_wheel.scroll_ack == 2
    end
  end
end
