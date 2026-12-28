defmodule MingaEditor.UI.Picker.CommandHelpSourceTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Keymap.Active, as: ActiveKeymap
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.Commands.Help
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Windows
  alias MingaEditor.Window
  alias MingaEditor.UI.Picker.CommandHelpSource
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item

  defp build_state do
    {:ok, buf} =
      DynamicSupervisor.start_child(
        Minga.Buffer.Supervisor,
        {BufferProcess, content: "", buffer_name: "test.txt"}
      )

    {:ok, keymap} = ActiveKeymap.start_link(name: nil)
    {:ok, options} = Minga.Config.Options.start_link(name: nil)

    %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: nil},
      interaction: %MingaEditor.State.Interaction{keymap_server: keymap, options_server: options},
      workspace: %MingaEditor.Session.State{
        windows: Windows.new({:leaf, 1}, 1, 2, %{1 => Window.new(1, buf, 30, 100)}),
        buffers: %Buffers{active: buf, list: [buf]}
      }
    }
  end

  defp build_context do
    state = build_state()
    Context.from_editor_state(state, %{command_help: Help.command_candidates(state)})
  end

  describe "title/0 and presentation callbacks" do
    test "returns Describe Command and declarative aligned metadata" do
      assert CommandHelpSource.title() == "Describe Command"
      assert CommandHelpSource.row_layout() == :aligned_rail
      assert CommandHelpSource.label_style() == :proportional
      assert CommandHelpSource.placeholder() == "Filter by description, command, or key…"
      assert CommandHelpSource.confirm_word() == "describe"
    end
  end

  describe "candidates/1" do
    test "returns items for registered commands with description label and :name rail" do
      candidates = CommandHelpSource.candidates(build_context())

      assert is_list(candidates)
      assert candidates != []
      assert Enum.all?(candidates, &match?(%Item{}, &1))

      save_item = Enum.find(candidates, &(&1.id == "command:save"))
      assert save_item != nil
      assert save_item.description == ":save"
      refute save_item.label =~ "save:"
      assert save_item.annotation =~ "SPC f s"
      assert save_item.search_text =~ "save"
      assert save_item.search_text =~ "SPC f s"
    end

    test "items are grouped and sorted by command name inside each group" do
      candidates = CommandHelpSource.candidates(build_context())
      groups = candidates |> Enum.map(& &1.group) |> Enum.dedup()

      assert groups in [["All Commands"], ["Recent", "All Commands"]]

      all_commands = Enum.filter(candidates, &(&1.group == "All Commands"))
      names = Enum.map(all_commands, & &1.description)
      assert names == Enum.sort(names)
    end
  end
end
