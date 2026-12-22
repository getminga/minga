defmodule MingaEditor.Input.ConfirmationPasteLaws do
  # Lynx starts Lake for the proof.
  use ExUnit.Case, async: false
  use Lynx.Case

  alias MingaEditor.Input.Paste

  @moduletag timeout: 120_000

  defp route(mode, buffer, text) do
    state = %{
      workspace: %{keymap_scope: :editor, buffers: %{active: buffer}, editing: %{mode: mode}}
    }

    Paste.handle(state, text).workspace.editing.mode
  end

  laws "a paste addressed to a confirmation cannot reach a document or command effect" do
    # A cutoff cannot return successfully. These are effect boundaries, not mocks that ignore edits.
    cutoff(Minga.Buffer)
    cutoff(MingaEditor.Editing)
    # Confirmation returns before choosing a document target or holding a paste for that document.
    cutoff(&MingaEditor.FocusOwner.buffer_edit_target/1)
    cutoff(&MingaEditor.Shell.Traditional.InFileReview.defer_paste/2)
    cutoff(MingaEditor.KeyDispatch)

    # Successful document paste retires completion requests; confirmation paste must never reach that effect.
    cutoff(&MingaEditor.CompletionHandling.dismiss/1)
    cutoff(Minga.Mode.CommandState)
    cutoff(MingaEditor.Shell.Traditional.NoticeWorkflow)
    cutoff(MingaEditor.Session.State)
    cutoff(&MingaEditor.dispatch_command/2)
    cutoff(&Kernel.inspect/1)

    law(confirmations_keep_their_input(buffer, text),
      requires: is_pid(buffer) and is_binary(text),
      expects:
        {route(:substitute_confirm, buffer, text), route(:extension_confirm, buffer, text),
         route(:tool_confirm, buffer, text), route(:delete_confirm, buffer, text)} ===
          {:substitute_confirm, :extension_confirm, :tool_confirm, :delete_confirm},
      proof: ~LEAN"first | rfl | (refine ⟨2, fun depth _ => ?_⟩; rfl)"
    )
  end
end
