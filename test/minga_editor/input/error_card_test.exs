defmodule MingaEditor.Input.ErrorCardTest do
  @moduledoc "An error card waits for you, folds repeats, gives up to esc in Normal mode, and opens Messages on its error."

  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Test.Call
  alias MingaEditor.Handlers.Notifications
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.UI.Panel.MessageStore

  @escape 27

  test "a failure is one error card with no timer, Messages last, and the same failure again counts a repeat" do
    ctx = start_editor("hello")

    state =
      Call.replace_state(ctx.editor, fn state ->
        state
        |> NoticeWorkflow.publish_failure("Save failed: :eacces")
        |> NoticeWorkflow.publish_failure("Save failed: :enospc")
      end)

    assert [card] = state.feedback.notifications.items

    assert %{id: "failure:Save failed", level: :error, title: "Save failed", body: ":enospc"} =
             card

    assert card.repeat_count == 2
    assert card.auto_dismiss_ms == nil
    assert %{id: "messages", label: "Messages", key: "SPC b m"} = List.last(card.actions)
    assert state.shell_runtime.state.notice.message == nil
  end

  test "esc in Normal mode dismisses only the newest card" do
    ctx = start_editor("hello")

    Call.replace_state(ctx.editor, fn state ->
      state
      |> NoticeWorkflow.publish_failure("Paste failed: :closed")
      |> NoticeWorkflow.publish_failure("Find failed: bad pattern")
    end)

    send_key_sync(ctx, @escape)

    assert ["Paste failed"] = Enum.map(editor_state(ctx).feedback.notifications.items, & &1.title)
    assert buffer_content(ctx) == "hello"
  end

  test "SPC b m opens Messages on the newest card's error and closes that card" do
    ctx = start_editor("hello")

    Call.replace_state(ctx.editor, fn state ->
      store =
        state.render.message_store
        |> MessageStore.append("Save failed: :eacces", :error)
        |> MessageStore.append("Config reloaded", :info)

      state = put_in(state.render.message_store, store)
      Notifications.report_failure(state, "Save failed: :eacces")
    end)

    send_keys_sync(ctx, "<Space>bm")
    opened = editor_state(ctx)
    shell = opened.shell_runtime.state

    # The card's own log entry may land after the seeded one; either way Messages selects the newest matching error.
    row =
      MessageStore.newest_matching(opened.render.message_store, :error, "Save failed: :eacces")

    assert is_integer(row)

    assert Drawers.focused?(ShellState.drawers(shell), :output)
    assert %{preset: :messages, selected_id: ^row, follow: false} = shell.output
    assert opened.feedback.notifications.items == []
  end

  test "a click on the card or its Messages action opens Messages and closes the card" do
    ctx = start_editor("hello")

    Call.replace_state(ctx.editor, fn state ->
      store =
        state.render.message_store
        |> MessageStore.append("Remote reload failed: :timeout", :error)
        |> MessageStore.append("Config reloaded", :info)

      state
      |> put_in([Access.key!(:render), Access.key!(:message_store)], store)
      |> NoticeWorkflow.publish_failure("Remote reload failed: :timeout")
    end)

    send(
      ctx.editor,
      {:minga_input,
       {:gui_action, {:notification_action, "failure:Remote reload failed", "messages"}}}
    )

    opened = editor_state(ctx)

    # The card's own log entry may land after the seeded one; either way Messages selects the newest matching error.
    row =
      MessageStore.newest_matching(
        opened.render.message_store,
        :error,
        "Remote reload failed: :timeout"
      )

    assert is_integer(row)
    assert Drawers.showing?(ShellState.drawers(opened.shell_runtime.state), :output)

    assert %{preset: :messages, selected_id: ^row, follow: false} =
             opened.shell_runtime.state.output

    assert opened.feedback.notifications.items == []
  end
end
