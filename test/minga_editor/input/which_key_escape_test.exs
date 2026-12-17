defmodule MingaEditor.Input.WhichKeyEscapeTest do
  @moduledoc """
  Escape during a `SPC` leader walk cancels everything typed before it, including a count, so the next command starts fresh (`KeyLeaderParentAndOwner` in `specs/modal-fsm/ModalConformance.tla`).
  """

  use Minga.Test.EditorCase, async: true

  test "Escape in a SPC leader walk drops the typed count, so dd then deletes one line" do
    ctx = start_editor("one\ntwo\nthree\nfour\nfive")

    send_keys_sync(ctx, "3<SPC><Esc>dd")

    assert buffer_content(ctx) == "two\nthree\nfour\nfive"
  end
end
