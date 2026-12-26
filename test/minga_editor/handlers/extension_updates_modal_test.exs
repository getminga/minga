defmodule MingaEditor.Handlers.ExtensionUpdatesModalTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Editing.Completion
  alias Minga.Extension.UpdatesAvailableEvent
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.State.ModalOverlay.Completion, as: CompletionPayload
  alias MingaEditor.State.ModalOverlay.Conflict

  test "update checks wait for the picker or conflict to release input" do
    for owner <- [:picker, :conflict] do
      ctx = start_editor("draft")

      case owner do
        :picker ->
          send_gui_action_sync(ctx, {:execute_command, "find_file"})
          assert picker_open?(ctx)

        :conflict ->
          :sys.replace_state(ctx.editor, fn state ->
            payload = Conflict.new(state.workspace.buffers.active, "draft")
            ModalWorkflow.open(state, {:conflict, payload})
          end)
      end

      offer_update(ctx)
      assert editor_mode(ctx) == :normal
      assert {^owner, _} = editor_state(ctx).shell_runtime.state.modal

      send_keys_sync(ctx, if(owner == :picker, do: "<Esc>", else: "k"))

      assert editor_mode(ctx) == :extension_confirm
      assert editor_state(ctx).shell_runtime.state.modal == :none
    end
  end

  test "an update check waits for Inline Ask to release keyboard focus" do
    ctx = start_editor("draft")
    :sys.replace_state(ctx.editor, &MingaEditor.Commands.InlineAsk.open/1)
    assert MingaEditor.FocusOwner.derive(editor_state(ctx)).surface == :inline_ask

    offer_update(ctx)
    assert editor_mode(ctx) == :normal
    assert MingaEditor.FocusOwner.derive(editor_state(ctx)).surface == :inline_ask

    send_keys_sync(ctx, "<Esc>")
    assert editor_mode(ctx) == :extension_confirm
  end

  test "an update check does not interrupt insertion or leave completion behind" do
    ctx = start_editor("draft")
    send_keys_sync(ctx, "i")

    :sys.replace_state(ctx.editor, fn state ->
      completion = Completion.new([%{label: "word", insert_text: "word"}], {0, 0})
      ModalWorkflow.open(state, {:completion, CompletionPayload.new(nil, completion: completion)})
    end)

    offer_update(ctx)
    assert editor_mode(ctx) == :insert
    assert %Completion{} = ModalWorkflow.completion(editor_state(ctx))

    send_keys_sync(ctx, "<Esc>")
    assert editor_mode(ctx) == :insert
    assert ModalWorkflow.completion(editor_state(ctx)) == nil

    send_keys_sync(ctx, "<Esc>")
    assert editor_mode(ctx) == :extension_confirm
    assert editor_state(ctx).shell_runtime.state.modal == :none
  end

  defp offer_update(ctx) do
    update = %{
      name: :example_extension,
      source_type: :hex,
      old_ref: "1.0.0",
      new_ref: "1.1.0",
      commit_count: 0,
      branch: nil,
      pinned: false
    }

    send(
      ctx.editor,
      {:minga_event, :extension_updates_available, %UpdatesAvailableEvent{updates: [update]}}
    )
  end
end
