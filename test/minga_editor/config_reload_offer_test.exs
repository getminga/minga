defmodule MingaEditor.ConfigReloadOfferTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias MingaEditor.UI.NotificationCenter

  @tag :tmp_dir
  test "saving a project config offers to reload it", %{tmp_dir: root} do
    path = Path.join(root, ".minga.exs")
    File.write!(path, "use Minga.Config\n")
    ctx = start_editor("use Minga.Config\n", file_path: path, project_root: root)

    send_keys_sync(ctx, ":w<CR>")

    assert [notification] = offers(ctx)
    assert notification.title == "Configuration saved"
    assert [%{dispatch: {:command, :reload_config}}] = notification.actions
  end

  @tag :tmp_dir
  test "saving any other file offers nothing", %{tmp_dir: root} do
    path = Path.join(root, "notes.exs")
    File.write!(path, "1\n")
    ctx = start_editor("1\n", file_path: path, project_root: root)

    send_keys_sync(ctx, ":w<CR>")

    assert offers(ctx) == []
  end

  defp offers(%{editor: editor}) do
    editor
    |> :sys.get_state()
    |> then(& &1.feedback.notifications)
    |> NotificationCenter.list()
    |> Enum.filter(&(&1.id == "config:saved"))
  end
end
