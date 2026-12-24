defmodule MingaEditor.Commands.DescribeKeyGuiTest do
  use ExUnit.Case, async: false

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Command
  alias Minga.Command.Registry, as: CommandRegistry
  alias Minga.Config.Options
  alias Minga.Keymap.Active, as: ActiveKeymap
  alias MingaEditor.Commands
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Frontend

  setup do
    source = {:extension, :describe_key_gui_test}

    :ok =
      CommandRegistry.register_command(
        CommandRegistry,
        source,
        %Command{
          name: :git_diff_toggle_layout,
          description: "Toggle side-by-side diff",
          requires_buffer: false,
          execute: & &1
        }
      )

    on_exit(fn -> CommandRegistry.unregister_source(source) end)
    :ok
  end

  defp build_gui_state(scope, filetype) do
    {:ok, buf} =
      DynamicSupervisor.start_child(
        Minga.Buffer.Supervisor,
        {BufferProcess, content: "defmodule Foo do\nend\n", buffer_name: "foo.ex"}
      )

    BufferProcess.set_filetype(buf, filetype)
    {:ok, keymap} = ActiveKeymap.start_link(name: nil)
    {:ok, options} = Options.start_link(name: nil)

    :ok =
      ActiveKeymap.bind(
        keymap,
        :normal,
        "SPC g d",
        :git_diff_file,
        "View diff",
        []
      )

    %EditorState{
      frontend: %Frontend{
        port_manager: nil,
        capabilities: Capabilities.for_backend(:native_gui)
      },
      interaction: %MingaEditor.State.Interaction{keymap_server: keymap, options_server: options},
      workspace: %MingaEditor.Session.State{
        buffers: %Buffers{active: buf, list: [buf]},
        keymap_scope: scope
      }
    }
  end

  defp describe_keys(state, keys) do
    state = Commands.execute(state, :describe_key)

    Enum.reduce_while(keys, state, fn key, acc ->
      ms = acc.workspace.editing.mode_state

      case Minga.Mode.Normal.handle_key(key, ms) do
        {:continue, new_ms} ->
          {:cont, MingaEditor.Editing.update_mode_state(acc, fn _ -> new_ms end)}

        {:execute, cmd, _new_ms} ->
          {:halt, cmd}
      end
    end)
  end

  test "SPC h k resolves GUI-only SPC g d s and promoted SPC g d f bindings" do
    state = build_gui_state(:editor, :elixir)

    assert {:describe_key_result, "SPC g d s", :git_diff_toggle_layout,
            "Toggle side-by-side diff"} =
             describe_keys(state, [{?\s, 0}, {?g, 0}, {?d, 0}, {?s, 0}])

    assert {:describe_key_result, "SPC g d f", :git_diff_file, "View diff"} =
             describe_keys(state, [{?\s, 0}, {?g, 0}, {?d, 0}, {?f, 0}])
  end

  test "SPC h k still resolves :agent and :editor SPC m bindings with GUI leader trie" do
    agent_state = build_gui_state(:agent, :elixir)

    assert {:describe_key_result, "SPC m m", :agent_pick_model, "Pick model"} =
             describe_keys(agent_state, [{?\s, 0}, {?m, 0}, {?m, 0}])

    assert {:describe_key_result, "SPC m a", :agent_session_archive, "Archive or unarchive agent"} =
             describe_keys(agent_state, [{?\s, 0}, {?m, 0}, {?a, 0}])

    editor_state = build_gui_state(:editor, :elixir)

    assert {:describe_key_result, "SPC m a", :alternate_file, "Alternate file"} =
             describe_keys(editor_state, [{?\s, 0}, {?m, 0}, {?a, 0}])
  end
end
