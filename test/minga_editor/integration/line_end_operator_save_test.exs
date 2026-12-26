defmodule MingaEditor.Integration.LineEndOperatorSaveTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer
  alias Minga.Config.Options
  alias MingaEditor.CommandStateHelpers
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.Input.Router
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.State.{ExtensionSurfaces, Interaction}

  setup_all do
    options = start_supervised!({Options, name: nil})
    events = __MODULE__.Events
    start_supervised!(Minga.Events.child_spec(name: events))
    %{options_server: options, events_registry: events}
  end

  for separator <- ["\r\n", "\n"],
      {keys, lines} <- [
        {"lD", ["a", "beta", "gamma", ""]},
        {"ld$", ["a", "beta", "gamma", ""]},
        {"Cz<Esc>", ["z", "beta", "gamma", ""]},
        {"lc$z<Esc>", ["az", "beta", "gamma", ""]},
        {"ld2$", ["a", "gamma", ""]},
        {"lc2$z<Esc>", ["az", "gamma", ""]},
        {"J", ["alpha beta", "gamma", ""]},
        {"dd", ["beta", "gamma", ""]}
      ],
      {keys, separator} != {"ld2$", "\r\n"} do
    source = Enum.join(["alpha", "beta", "gamma", ""], separator)
    expected = Enum.join(lines, separator)

    test "#{keys} keeps #{inspect(separator)} intact", context do
      assert_edit(context, unquote(source), unquote(keys), unquote(expected))
    end
  end

  for wrap <- [true, false],
      separator <- ["\r\n", "\n"],
      {keys, lines} <- [
        {"D", ["", "beta", "gamma", ""]},
        {"$D", ["alph", "beta", "gamma", ""]},
        {"A!<Esc>", ["alpha!", "beta", "gamma", ""]},
        {"$x", ["alph", "beta", "gamma", ""]}
      ],
      {keys, separator, wrap} != {"$x", "\n", false} do
    source = Enum.join(["alpha", "beta", "gamma", ""], separator)
    expected = Enum.join(lines, separator)

    test "#{keys} keeps #{inspect(separator)} with wrap=#{wrap}", context do
      assert_edit(context, unquote(source), unquote(keys), unquote(expected), wrap: unquote(wrap))
    end
  end

  for separator <- ["\r\n", "\n"],
      {keys, lines} <- [
        {"jD", ["alpha", "", "gamma", ""]},
        {"jd$", ["alpha", "", "gamma", ""]},
        {"jCz<Esc>", ["alpha", "z", "gamma", ""]},
        {"jc$z<Esc>", ["alpha", "z", "gamma", ""]},
        {"ld2$", ["a", "gamma", ""]},
        {"lc2$z<Esc>", ["az", "gamma", ""]}
      ] do
    source = Enum.join(["alpha", "", "gamma", ""], separator)
    expected = Enum.join(lines, separator)

    test "#{keys} preserves the blank target's #{inspect(separator)} terminator", context do
      assert_edit(context, unquote(source), unquote(keys), unquote(expected))
    end
  end

  @tag :tmp_dir
  test "counted delete saves CRLF without normalization", context do
    assert_saved(context, "alpha\r\nbeta\r\ngamma\r\n", "ld2$", "a\r\ngamma\r\n")
  end

  @tag :tmp_dir
  test "$x saves LF without normalization when wrap is off", context do
    assert_saved(context, "alpha\nbeta\ngamma\n", "$x", "alph\nbeta\ngamma\n", wrap: false)
  end

  @tag :tmp_dir
  test "counted change then :w retains a mixed target line's actual separator", %{
    tmp_dir: root,
    options_server: options,
    events_registry: events
  } do
    source = "alpha\r\nbeta\ngamma\r\n"
    expected = "az\ngamma\r\n"
    path = Path.join(root, "document.txt")
    File.write!(path, source)

    ctx =
      start_editor(source,
        file_path: path,
        project_root: root,
        options_server: options,
        events_registry: events
      )

    assert {:ok, 0} = Buffer.set_option(active_buffer(ctx), :auto_save_delay_ms, 0)
    send_keys_sync(ctx, "lc2$z<Esc>")
    assert buffer_content(ctx) == expected
    assert File.read!(path) == source
    send_keys_sync(ctx, ":w<CR>")
    assert File.read!(path) == expected
  end

  test "counted change crosses a CRLF before a blank LF line without leaving CR", context do
    assert_edit(context, "alpha\r\n\ngamma\r\n", "lc2$z<Esc>", "az\ngamma\r\n")
  end

  @tag :tmp_dir
  test "a bare CR on an unterminated final line is content, not a line ending", context do
    assert_saved(context, "alpha\r\nbeta\r", "jllllD", "alpha\r\nbeta")
  end

  defp assert_saved(%{tmp_dir: root} = context, source, keys, expected, opts \\ []) do
    path = Path.join(root, "document.txt")
    File.write!(path, source)

    edited =
      assert_edit(context, source, keys, expected,
        file_path: path,
        wrap: Keyword.get(opts, :wrap, true)
      )

    assert File.read!(path) == source
    BufferManagement.execute(edited, :save)
    assert File.read!(path) == expected
  end

  defp assert_edit(context, source, keys, expected, opts \\ []) do
    buffer =
      CommandStateHelpers.start_buffer(
        source,
        Map.take(context, [:options_server, :events_registry])
        |> Map.to_list()
        |> Keyword.merge(Keyword.take(opts, [:file_path]))
      )

    assert {:ok, 0} = Buffer.set_option(buffer, :auto_save_delay_ms, 0)
    assert {:ok, _} = Buffer.set_option(buffer, :wrap, Keyword.get(opts, :wrap, true))
    state = TestHelpers.base_state(buffer: buffer, rendering: :disabled, parser_manager: nil)

    state = %{
      state
      | extension_surfaces:
          ExtensionSurfaces.install_events_registry(
            state.extension_surfaces,
            context.events_registry
          ),
        interaction: Interaction.new(options_server: context.options_server)
    }

    edited =
      keys
      |> String.replace("<Esc>", <<27>>)
      |> String.to_charlist()
      |> Enum.reduce(state, &Router.dispatch(&2, &1, 0))

    assert Buffer.content(buffer) == expected
    edited
  end
end
