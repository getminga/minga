defmodule MingaEditor.Integration.DiagnosticPickerTargetTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer
  alias Minga.Diagnostics
  alias Minga.Diagnostics.Diagnostic
  alias Minga.LSP.SyncServer
  alias MingaEditor.Target
  alias MingaEditor.UI.Picker.Item.Status

  for input <- [:keyboard, :click] do
    @tag :tmp_dir
    test "#{input} cannot move another file to the location of a retired diagnostic", %{
      tmp_dir: dir
    } do
      other_path = Path.join(dir, "other.txt")
      origin_path = Path.join(dir, "origin.txt")
      File.write!(other_path, "first\nsecond\nthird")
      File.write!(origin_path, "first\nsecond")
      ctx = start_editor("first\nsecond\nthird", file_path: other_path)
      send_keys_sync(ctx, "G0:e #{origin_path}<CR>")
      origin = active_window_buffer(ctx)
      uri = SyncServer.path_to_uri(origin_path)

      Diagnostics.publish(:test, uri, [
        %Diagnostic{
          range: %{start_line: 1, start_col: 1, end_line: 1, end_col: 2},
          message: "origin only",
          severity: :error
        }
      ])

      on_exit(fn -> Diagnostics.clear(:test, uri) end)

      activate(ctx, unquote(input), offer_diagnostic(ctx))
      assert Buffer.cursor(origin) == {1, 1}
      target = offer_diagnostic(ctx)
      assert {:ok, ^origin_path} = Buffer.close_if_clean(origin)
      wait_until(ctx, fn state -> origin not in state.workspace.buffers.list end)
      assert active_window_buffer(ctx) == ctx.buffer
      assert Buffer.cursor(ctx.buffer) == {2, 0}

      activate(ctx, unquote(input), target)

      assert Buffer.cursor(ctx.buffer) == {2, 0}
      assert notice_message(ctx) == "Diagnostic location is no longer available"
      assert {:picker, _} = editor_state(ctx).shell_runtime.state.modal
      send_keys_sync(ctx, "<Esc>i!<Esc>")
      assert Buffer.content(ctx.buffer) == "first\nsecond\n!third"
    end
  end

  defp offer_diagnostic(ctx) do
    send_gui_action_sync(ctx, {:execute_command, "diagnostic_picker"})

    {:picker, %{picker_ui: %{activation_offer: offer}}} =
      editor_state(ctx).shell_runtime.state.modal

    [
      {id, 0,
       %{label: "origin only", description: "2:2", status: %Status{tone: :error, text: "error"}}}
    ] =
      offer.items

    %Target{
      surface: :picker,
      intent: :activate_item,
      generation: offer.generation,
      item_id: <<id::32>>
    }
  end

  defp activate(ctx, :keyboard, _target), do: send_keys_sync(ctx, "<CR>")
  defp activate(ctx, :click, target), do: send_gui_action_sync(ctx, target)
end
