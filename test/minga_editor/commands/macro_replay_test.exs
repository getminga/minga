defmodule MingaEditor.Commands.MacroReplayTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  @content "alpha\nbravo\ncharlie"

  test "a recorded macro stops when its next motion cannot move" do
    ctx = start_editor(@content)
    send_keys_sync(ctx, "qaj0xquG0@a")

    assert buffer_content(ctx) == @content
    assert buffer_cursor(ctx) == {2, 0}

    send_keys_sync(ctx, "x")
    assert buffer_content(ctx) == "alpha\nbravo\nharlie"
  end

  test "counted replay preserves successful edits and stops at the boundary" do
    ctx = start_editor(@content)
    send_keys_sync(ctx, "qaj0xqugg4@a")

    assert buffer_content(ctx) == "alpha\nravo\nharlie"
    assert buffer_cursor(ctx) == {2, 0}

    send_keys_sync(ctx, "gg@a")
    assert buffer_content(ctx) == "alpha\navo\nharlie"
  end

  test "a failed find during recording does not drop subsequent recorded keys" do
    ctx = start_editor("abc\nazc")
    send_keys_sync(ctx, "qafzxq")
    assert buffer_content(ctx) == "bc\nazc"

    send_keys_sync(ctx, "j0@a")
    assert buffer_content(ctx) == "bc\nac"
  end

  test "failed find during playback remembers its target and does not poison the next playback" do
    ctx = start_editor("azc\nabc\nazc")
    send_keys_sync(ctx, "qafzxquj0@a")
    assert buffer_content(ctx) == "azc\nabc\nazc"
    assert buffer_cursor(ctx) == {1, 0}

    send_keys_sync(ctx, "j0;")
    assert buffer_cursor(ctx) == {2, 1}

    send_keys_sync(ctx, "0@a")
    assert buffer_content(ctx) == "azc\nabc\nac"
  end

  test "insert escape at the first column does not abort a following normal motion" do
    ctx = start_editor(@content)
    send_keys_sync(ctx, "qaiZ<BS><Esc>j0xq")
    assert buffer_content(ctx) == "alpha\nravo\ncharlie"

    send_keys_sync(ctx, "gg0@a")
    assert buffer_content(ctx) == "alpha\navo\ncharlie"
  end
end
