defmodule MingaEditor.ConfigCompletionAcceptanceTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Config.Options

  for {source, keys, expected, option, filetype, value} <- [
        {"  set :, 4", "f:atab_w", "  set :tab_width, 4", :tab_width, nil, 4},
        {"set :line_numbers, :", "Arel", "set :line_numbers, :relative", :line_numbers, nil,
         :relative},
        {"  set :line_numbers,  ", "Arel", "  set :line_numbers,  :relative", :line_numbers, nil,
         :relative},
        {"set :line_numbers, ", "A:rel", "set :line_numbers, :relative", :line_numbers, nil,
         :relative},
        {"set :theme, :", "Aastroda", "set :theme, :astrodark", :theme, nil, :astrodark},
        {"set :theme, ", "Aastrodark", "set :theme, :astrodark", :theme, nil, :astrodark},
        {"for_filetype :, tab_width: 4", "f:aelix", "for_filetype :elixir, tab_width: 4",
         :tab_width, :elixir, 4},
        {"set :autopair, ", "Afal", "set :autopair, false", :autopair, nil, false},
        {"set :autopair, :", "Afal", "set :autopair, false", :autopair, nil, false}
      ] do
    @tag :tmp_dir
    test "accepting completion from #{inspect(source)} with #{inspect(keys)}", %{tmp_dir: root} do
      path = Path.join(root, ".minga.exs")
      File.write!(path, unquote(source))
      ctx = start_editor(unquote(source), file_path: path, project_root: root)

      send_keys_sync(ctx, unquote(keys))
      assert completion_visible?(ctx)
      send_key_sync(ctx, 13)

      refute completion_visible?(ctx), "accepting must not reopen the menu"
      actual = buffer_content(ctx)
      assert actual == unquote(expected)

      # Evaluate the resulting expression with the same DSL the loader uses,
      # against a private options registry rather than the running editor's.
      options = start_supervised!({Options, name: nil})
      Process.put(:minga_config_options, options)
      assert {:ok, _binding} = Code.eval_string("use Minga.Config\n" <> actual, [], file: path)

      assert Options.get_for_filetype(options, unquote(option), unquote(filetype)) ==
               unquote(value)
    end
  end

  @tag :tmp_dir
  test "Escape closes the menu and the next Escape leaves insert mode", %{tmp_dir: root} do
    path = Path.join(root, ".minga.exs")
    File.write!(path, "set :autopair, ")
    ctx = start_editor("set :autopair, ", file_path: path, project_root: root)

    send_keys_sync(ctx, "A:")
    assert completion_visible?(ctx)

    send_key_sync(ctx, 27)
    refute completion_visible?(ctx)
    assert editor_mode(ctx) == :insert
    assert buffer_content(ctx) == "set :autopair, :"

    send_key_sync(ctx, 27)
    assert editor_mode(ctx) == :normal
  end

  @tag :tmp_dir
  test "the menu closes once the only remaining value is typed in full", %{tmp_dir: root} do
    path = Path.join(root, ".minga.exs")
    File.write!(path, "set :autopair, ")
    ctx = start_editor("set :autopair, ", file_path: path, project_root: root)

    send_keys_sync(ctx, "Afals")
    assert completion_visible?(ctx)

    send_keys_sync(ctx, "e")
    refute completion_visible?(ctx)
    assert buffer_content(ctx) == "set :autopair, false"
  end
end
