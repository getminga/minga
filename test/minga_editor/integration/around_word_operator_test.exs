defmodule MingaEditor.Integration.AroundWordOperatorTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer
  alias Minga.Config.Advice
  alias MingaEditor.Editing
  alias MingaEditor.State.Registers

  for {label, keys, contents, col, lock?} <- [
        {"read-only", "caw", "one two", 3, true},
        {"locked pair", "ci(", "(one)", 2, true},
        {"missing quoted text", "ca\"", "plain", 2, false},
        {"missing following word", "caw", "one   ", 4, false},
        {"missing second word", "c2aw", "one two", 3, false}
      ] do
    test "a change rejected by the buffer (#{label}) retains the register and stays in Normal" do
      {ctx, advice} = start_advised_editor("one two")
      send_keys_sync(ctx, "yy")
      :ok = Minga.Events.subscribe(:mode_changed, __MODULE__, ctx.events_registry)

      :ok =
        Advice.register(advice, :before, :change_text_object, fn state ->
          :ok = Buffer.replace_content(ctx.buffer, unquote(contents))
          :ok = Buffer.move_to(ctx.buffer, {0, unquote(col)})
          :ok = Buffer.set_read_only(ctx.buffer, unquote(lock?))
          state
        end)

      send_keys_sync(ctx, unquote(keys))
      assert buffer_content(ctx) == unquote(contents)
      assert editor_mode(ctx) == :normal
      assert unnamed_register(ctx) == {"one two\n", :linewise}
      refute_received {:minga_event, :mode_changed, %Minga.Events.ModeEvent{new: :insert}}
    end
  end

  test "a missed change discards its named register and preserves the last dot repeat" do
    ctx = start_editor("one two")
    send_keys_sync(ctx, "x\"aci(")
    assert editor_mode(ctx) == :normal
    send_keys_sync(ctx, ".")
    assert buffer_content(ctx) == "e two"
    assert unnamed_register(ctx) == {"n", :charwise}
    refute Registers.get(Editing.registers(editor_state(ctx)), "a")
  end

  test "before advice changes the resolved word and its register together" do
    {ctx, advice} = start_advised_editor("one two three")
    :ok = Buffer.move_to(ctx.buffer, {0, 3})

    :ok =
      Advice.register(advice, :before, :delete_text_object, fn state ->
        :ok = Buffer.move_to(ctx.buffer, {0, 7})
        state
      end)

    send_keys_sync(ctx, "daw")
    assert buffer_content(ctx) == "one two"
    assert buffer_cursor(ctx) == {0, 6}
    assert unnamed_register(ctx) == {" three", :charwise}
  end

  test "private advice retargets a word motion only in the editor that owns it" do
    {advised, advice} = start_advised_editor("one two three four")
    other = start_editor("one two three four")

    :ok =
      Advice.register(advice, :before, :delete_motion, fn state ->
        :ok = Buffer.move_to(advised.buffer, {0, 8})
        state
      end)

    send_keys_sync(advised, "dw")
    send_keys_sync(other, "dw")

    assert buffer_content(advised) == "one two four"
    assert unnamed_register(advised) == {"three ", :charwise}
    assert buffer_content(other) == "two three four"
    assert unnamed_register(other) == {"one ", :charwise}
  end

  defp unnamed_register(ctx) do
    ctx |> editor_state() |> Editing.registers() |> Registers.get("")
  end
end
