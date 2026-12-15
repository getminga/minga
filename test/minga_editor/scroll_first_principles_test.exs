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
  alias MingaEditor.FoldMap
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Frontend.Protocol.ScrollBatch
  alias MingaEditor.Mouse
  alias MingaEditor.Renderer.EditHistory
  alias MingaEditor.Renderer.WindowCache
  alias MingaEditor.Startup
  alias MingaEditor.State.Windows
  alias MingaEditor.Viewport
  alias MingaEditor.Window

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
        fold_generation: 0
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
        fold_generation: 0
      }

      after_batch = Mouse.handle_scroll_batch(state, stale_fold_batch)
      updated = after_batch.workspace.windows.map[win_id]

      assert updated.viewport.top == 15
      assert FoldMap.visible_to_buffer(updated.fold_map, updated.viewport.top) == 20
      assert updated.scroll_ack == 17
      assert updated.scroll_echo_anchor == nil
      assert Window.authoritative_scroll_seq(updated) == auth_before + 1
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
        fold_generation: shifted_win.fold_generation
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
        fold_generation: win0.fold_generation
      }

      after_batch = Mouse.handle_scroll_batch(state, stale_batch)
      updated = after_batch.workspace.windows.map[win_id]

      assert updated.viewport.top == win0.viewport.top
      assert updated.scroll_ack == 19
      assert updated.scroll_echo_anchor == nil
      assert Window.authoritative_scroll_seq(updated) == auth_before + 1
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
      assert Window.authoritative_scroll_seq(replaced) == auth_before + 1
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
        scroll_bounds: [{1, 0}, {0, 1}],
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
end
