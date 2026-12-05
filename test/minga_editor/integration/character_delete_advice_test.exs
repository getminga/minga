defmodule MingaEditor.Integration.CharacterDeleteAdviceTest do
  # Editor command advice is registered in the shared config advice table.
  use Minga.Test.EditorCase, async: false, rendering: :disabled

  alias Minga.Buffer
  alias Minga.Config.Advice
  alias MingaEditor.Editing
  alias MingaEditor.State.Registers

  test "s refused by command advice never enters Insert or replaces the previous edit" do
    ctx = start_editor("seed\nabc")
    send_keys_sync(ctx, "i!<Esc>yyj0")
    :ok = Minga.Events.subscribe(:mode_changed, __MODULE__, ctx.events_registry)
    on_exit(fn -> Advice.reset() end)

    :ok =
      Advice.register(:before, :delete_chars_at, fn state ->
        :ok = Buffer.set_read_only(ctx.buffer, true)
        state
      end)

    send_keys_sync(ctx, "2s")
    assert buffer_content(ctx) == "!seed\nabc"
    assert editor_mode(ctx) == :normal

    assert ctx |> editor_state() |> Editing.registers() |> Registers.get("") ==
             {"!seed\n", :linewise}

    refute_received {:minga_event, :mode_changed, %Minga.Events.ModeEvent{new: :insert}}

    :ok = Buffer.set_read_only(ctx.buffer, false)
    send_keys_sync(ctx, ".")
    assert buffer_content(ctx) == "!seed\n!abc"
  end

  @tag :tmp_dir
  test "s uses the advised target's read-only admission", %{tmp_dir: root} do
    original = Path.join(root, "original.txt")
    other = Path.join(root, "other.txt")
    File.write!(original, "seed")
    File.write!(other, "protected")
    ctx = start_editor("seed", file_path: original, project_root: root)
    send_keys_sync(ctx, ":e #{other}<CR>")
    other_buffer = active_buffer(ctx)
    :ok = Buffer.set_read_only(other_buffer, true)
    send_keys_sync(ctx, ":e #{original}<CR>")
    original_buffer = active_buffer(ctx)
    send_keys_sync(ctx, "i!<Esc>yy")
    on_exit(fn -> Advice.reset() end)

    :ok =
      Advice.register(:before, :delete_chars_at, fn state ->
        MingaEditor.Commands.execute(state, :buffer_next)
      end)

    send_keys_sync(ctx, "2s")
    assert active_buffer(ctx) == other_buffer
    assert Buffer.content(other_buffer) == "protected"
    assert Buffer.content(original_buffer) == "!seed"
    assert editor_mode(ctx) == :normal

    assert ctx |> editor_state() |> Editing.registers() |> Registers.get("") ==
             {"!seed\n", :linewise}
  end
end
