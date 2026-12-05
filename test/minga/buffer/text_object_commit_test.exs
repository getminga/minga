defmodule Minga.Buffer.TextObjectCommitTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer

  for {shape, object} <- [
        {"nonempty", {:charwise, {0, 1}, {0, 3}}},
        {"empty", {:charwise, {1, 1}, {1, 0}}},
        {"linewise", {:linewise, {0, 0}, {1, 0}}}
      ] do
    test "a #{shape} change cannot edit or move a buffer locked after resolution" do
      buffer = start_supervised!({Buffer, content: "(abc)\n()"})
      version = Buffer.version(buffer)
      :ok = Buffer.set_read_only(buffer, true)

      assert {:error, :read_only} =
               Buffer.apply_text_object_at_version(
                 buffer,
                 version,
                 :change,
                 unquote(Macro.escape(object))
               )

      assert Buffer.content(buffer) == "(abc)\n()"
      assert Buffer.cursor(buffer) == {0, 0}
      assert Buffer.version(buffer) == version
    end
  end

  test "a stale range cannot remove replacement text or yield it for a register" do
    buffer = start_supervised!({Buffer, content: "(old)"})
    version = Buffer.version(buffer)
    :ok = Buffer.replace_content(buffer, "(new)")

    for action <- [:change, :delete, :yank] do
      assert {:error, :stale} =
               Buffer.apply_text_object_at_version(
                 buffer,
                 version,
                 action,
                 {:charwise, {0, 1}, {0, 3}}
               )
    end

    assert Buffer.content(buffer) == "(new)"
  end
end
