defmodule MingaEditor.Commands.DescribeKeyGuiTest do
  use ExUnit.Case, async: false

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Config.Options
  alias Minga.Keymap.Active, as: ActiveKeymap
  alias MingaEditor.Commands
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Frontend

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
        "SPC V",
        :open_view,
        "Open view",
        native_gui_group:
          {"View", [{"f", :open_view, "Open view"}, {"s", :switch_layout, "Switch layout"}]}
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

  test "SPC h k describes the commands inside a native GUI leader group" do
    state = build_gui_state(:editor, :elixir)

    assert {:describe_key_result, "SPC V s", :switch_layout, "Switch layout"} =
             describe_keys(state, [{?\s, 0}, {?V, 0}, {?s, 0}])

    assert {:describe_key_result, "SPC V f", :open_view, "Open view"} =
             describe_keys(state, [{?\s, 0}, {?V, 0}, {?f, 0}])
  end

  test "SPC h k describes shared Normal prefixes even when a config binds the root key" do
    state = build_gui_state(:editor, :elixir)
    keymap = state.interaction.keymap_server
    scope = {:editor, :normal}

    assert :ok = ActiveKeymap.bind(keymap, scope, "g", :move_up, "Up")
    assert :ok = ActiveKeymap.bind(keymap, scope, "g x", :move_down, "Down")
    assert :ok = ActiveKeymap.bind(keymap, scope, "]", :move_up, "Up")
    assert :ok = ActiveKeymap.bind(keymap, scope, "] d", :move_down, "Down")

    assert :ok =
             ActiveKeymap.bind(keymap, scope, "] c", :next_git_hunk, "Next Git hunk",
               source: {:extension, :minga_git_extended},
               default: true
             )

    assert {:describe_key_result, "g x", :move_down, "Down"} =
             describe_keys(state, [{?g, 0}, {?x, 0}])

    assert {:describe_key_result, "] d", :move_down, "Down"} =
             describe_keys(state, [{?], 0}, {?d, 0}])

    assert {:describe_key_result, "] c", :next_git_hunk, "Next Git hunk"} =
             describe_keys(state, [{?], 0}, {?c, 0}])

    assert {:describe_key_result, "] e", :next_diagnostic, "Next diagnostic"} =
             describe_keys(state, [{?], 0}, {?e, 0}])
  end

  test "SPC h k renders Help for a text object jump" do
    state = build_gui_state(:editor, :elixir)
    result = describe_keys(state, [{?], 0}, {?f, 0}])
    state = Commands.execute(state, result)

    assert BufferProcess.content(state.workspace.buffers.help) =~
             "Command:     {:goto_next_textobject, :function}"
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
