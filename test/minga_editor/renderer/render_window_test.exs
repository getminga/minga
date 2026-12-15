defmodule MingaEditor.Renderer.RenderWindowTest do
  use ExUnit.Case, async: true

  alias MingaEditor.RenderPipeline.WindowIntent
  alias MingaEditor.Renderer.{RenderWindow, WindowCache}
  alias MingaEditor.Window

  test "cursor following reads the wheel gesture until an authoritative jump replaces it" do
    caret = {8, 2}
    moved = {8, 3}
    window = Window.new(1, self(), 24, 80, caret)

    detached =
      Enum.reduce(-1_040..-1_000//10, window, fn now, window ->
        Window.record_scroll_event(window, now, caret)
      end)

    frame = render_window(detached)
    # Cursor movement breaks wheel detachment immediately even within the 200ms velocity window.
    assert RenderWindow.scroll_follow_cursor?(frame, moved, -800)
    assert RenderWindow.scroll_follow_cursor?(frame, moved, -799)
    refute RenderWindow.scroll_follow_cursor?(frame, caret, -800)
    refute RenderWindow.scroll_follow_cursor?(frame, caret, -799)

    jumped = Window.mark_authoritative_scroll(detached)
    assert RenderWindow.scroll_follow_cursor?(render_window(jumped), caret, -800)

    wheel = Window.record_scroll_event(jumped, -799, caret)
    refute RenderWindow.scroll_follow_cursor?(render_window(wheel), caret, -799)
  end

  test "re-anchoring resets stale scroll_velocity so a second cursor move within 200ms still follows" do
    caret = {8, 2}
    moved1 = {9, 2}
    moved2 = {10, 2}
    window = Window.new(1, self(), 24, 80, caret)

    fast_detached =
      Enum.reduce(-1_050..-1_000//10, window, fn now, win ->
        Window.record_scroll_event(win, now, caret)
      end)

    frame1 = render_window(fast_detached)
    assert RenderWindow.scroll_follow_cursor?(frame1, moved1, -960)

    # Pipeline re-anchor on move 1 clears scroll_detach_cursor via observe_render.
    reanchored = Window.observe_render(fast_detached, frame1.viewport, 1, {:reanchored, 1})
    assert reanchored.scroll_detach_cursor == nil
    assert reanchored.scroll_velocity == MingaEditor.Window.ScrollVelocity.new()

    # Even if scroll_velocity were somehow non-idle with nil scroll_detach_cursor, follow holds unconditionally.
    non_idle_nil_detach = %{reanchored | scroll_velocity: fast_detached.scroll_velocity}
    frame2 = render_window(non_idle_nil_detach)
    assert RenderWindow.scroll_follow_cursor?(frame2, moved2, -950)
  end

  defp render_window(window) do
    RenderWindow.materialize(window.id, WindowIntent.from_window(window, []), WindowCache.reset())
  end
end
