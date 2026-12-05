defmodule MingaEditor.State.PaneFocusLaws do
  # Lynx invokes Lake in an external process.
  use ExUnit.Case, async: false
  use Lynx.Case

  alias Minga.Mode.SearchState
  alias Minga.Mode.VisualState
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Windows
  alias MingaEditor.Window

  @moduletag timeout: 120_000

  @workspace %SessionState{}
  @viewport MingaEditor.Viewport.new(20, 40)
  @left %Window{id: 1, content: {:empty, :semantic}, viewport: @viewport}
  @right %Window{id: 2, content: {:empty, :semantic}, viewport: @viewport, cursor: {4, 8}}
  @tree {:split, :vertical, {:leaf, 1}, {:leaf, 2}, 0}

  laws "leaving a searching buffer for an empty pane saves its origin rather than the preview" do
    cutoff_impls(Enumerable, except: [List])
    # Invalid mode fallback constructs an inspected exception; neither mode here uses it.
    cutoff(&Kernel.inspect/1)
    cutoff(&ArgumentError.exception/1)
    cutoff(&KeyError.exception/1)
    # The workspace is in editor scope, so leaving the agent queue is unreachable.
    cutoff(&MingaEditor.Agent.UIState.blur_queue/1)
    # The destination is an empty pane; buffer-list selection is not reached.
    # The shared-buffer and different-buffer effects are covered by the editor key tests.

    law(switch(pid, origin_line, origin_col, preview_line, preview_col),
      requires: is_pid(pid),
      expects:
        focus_projection(pid, {origin_line, origin_col}, {preview_line, preview_col}) ===
          {2, {origin_line, origin_col}, 17, {4, 8}, :normal},
      proof: ~LEAN"""
      cases pid <;> simp [«switch:requires/5», Erlang.erlang.«is_pid/1»,
        Lynx.Term.true, Lynx.Term.false] at requires
      case pid identity =>
        refine ⟨0, fun depth _ => ?_⟩
        change Erlang.erlang.«=:=/2» _ _ = _
        simp [Erlang.erlang.«=:=/2»]
      """
    )
  end

  laws "a committed pane change discards the selection, not the source cursor" do
    cutoff_impls(Enumerable, except: [List])
    cutoff(&Kernel.inspect/1)
    cutoff(&ArgumentError.exception/1)
    cutoff(&KeyError.exception/1)
    cutoff(&MingaEditor.Agent.UIState.blur_queue/1)

    law(switch_visual(pid, type, anchor, line, col),
      requires: is_pid(pid),
      expects:
        visual_projection(pid, type, anchor, {line, col}, 2) ===
          {2, {line, col}, :normal, Minga.Mode.initial_state()},
      proof: ~LEAN"""
      cases pid <;> simp [«switch_visual:requires/5», Erlang.erlang.«is_pid/1»,
        Lynx.Term.true, Lynx.Term.false] at requires
      case pid identity =>
        refine ⟨0, fun depth _ => ?_⟩
        change Erlang.erlang.«=:=/2» _ _ = _
        simp [Erlang.erlang.«=:=/2»]
      """
    )

    law(retain_visual(pid, type, anchor, cursor),
      requires: is_pid(pid),
      expects:
        visual_projection(pid, type, anchor, cursor, 1) ===
          {1, {0, 0}, :visual, %VisualState{visual_type: type, visual_anchor: anchor}},
      proof: ~LEAN"""
      cases pid <;> simp [«retain_visual:requires/4», Erlang.erlang.«is_pid/1»,
        Lynx.Term.true, Lynx.Term.false] at requires
      case pid identity =>
        refine ⟨0, fun depth _ => ?_⟩
        change Erlang.erlang.«=:=/2» _ _ = _
        simp [Erlang.erlang.«=:=/2»]
      """
    )
  end

  laws "leaving a pending operator cancels its recording, not the previous change or named register" do
    cutoff(&Kernel.inspect/1)
    cutoff(&ArgumentError.exception/1)
    cutoff(&KeyError.exception/1)

    law(cancel_operator(previous, keys, entries, steps),
      expects:
        cancel_projection(previous, keys, entries, steps) ===
          {:normal, Minga.Mode.initial_state(), :idle, [], previous, "", entries,
           {:recording, "q", [:cancel_pending | steps]}},
      proof: ~LEAN"""
      change Erlang.erlang.«=:=/2» _ _ = _
      simp [Erlang.erlang.«=:=/2»]
      """
    )
  end

  defp cancel_projection(previous, keys, entries, steps) do
    vim = %MingaEditor.VimState{
      mode: :operator_pending,
      mode_state: %Minga.Mode.OperatorPendingState{operator: :delete},
      change_recorder: %MingaEditor.ChangeRecorder{
        last_change: previous,
        phase: {:recording, keys}
      },
      reg: %MingaEditor.State.Registers{active: "a", registers: entries},
      macro_recorder: %MingaEditor.MacroRecorder{phase: {:recording, "q", steps}}
    }

    next = MingaEditor.VimState.leave_pane(vim)

    {next.mode, next.mode_state, next.change_recorder.phase, next.change_recorder.pending_keys,
     next.change_recorder.last_change, next.reg.active, next.reg.registers,
     next.macro_recorder.phase}
  end

  defp visual_projection(pid, type, anchor, cursor, target) do
    focused =
      pid
      |> workspace()
      |> SessionState.transition_mode(:visual, %VisualState{
        visual_type: type,
        visual_anchor: anchor
      })
      |> SessionState.focus_window(target, {cursor, 17})

    {focused.windows.active, Map.fetch!(focused.windows.map, 1).cursor, focused.editing.mode,
     focused.editing.mode_state}
  end

  defp workspace(pid) do
    left = %{@left | content: {:buffer, pid}}
    windows = Windows.new(@tree, 1, 3, %{1 => left, 2 => @right})
    buffers = %Buffers{active: pid, list: [pid]}
    %{@workspace | windows: windows, buffers: buffers}
  end

  defp focus_projection(pid, origin, preview) do
    workspace =
      pid
      |> workspace()
      |> SessionState.transition_mode(:search, %SearchState{
        direction: :forward,
        original_cursor: origin
      })

    focused = SessionState.focus_window(workspace, 2, {preview, 17})
    first = Map.fetch!(focused.windows.map, 1)
    second = Map.fetch!(focused.windows.map, 2)

    {focused.windows.active, first.cursor, first.cursor_sequence, second.cursor,
     focused.editing.mode}
  end
end
