defmodule MingaEditor.UI.Picker.AproposSourceTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Keymap.Active, as: ActiveKeymap
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.UI.Picker.AproposSource
  alias MingaEditor.UI.Picker.Context

  defp build_context do
    buf = start_supervised!({BufferProcess, content: "", buffer_name: "test.txt"})
    {:ok, keymap} = ActiveKeymap.start_link(name: nil)
    {:ok, options} = Minga.Config.Options.start_link(name: nil)

    Context.from_editor_state(%EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: nil},
      interaction: %MingaEditor.State.Interaction{keymap_server: keymap, options_server: options},
      workspace: %MingaEditor.Session.State{buffers: %Buffers{active: buf, list: [buf]}}
    })
  end

  test "SPC h a searches commands and options in one aligned list, grouped by kind" do
    assert AproposSource.row_layout() == :aligned_rail
    assert AproposSource.label_style() == :proportional
    assert AproposSource.placeholder() == "Filter by description, command, or key…"
    assert AproposSource.confirm_word() == "describe"

    candidates = AproposSource.candidates(build_context())

    save = Enum.find(candidates, &match?(%{id: {:command, :save}}, &1))
    assert save.group == "Commands"
    assert save.subgroup in ["Recent", "All Commands"]
    assert save.description == ":save"

    command_subgroups =
      candidates
      |> Enum.filter(&(&1.group == "Commands"))
      |> Enum.map(& &1.subgroup)
      |> Enum.dedup()

    assert command_subgroups in [["All Commands"], ["Recent", "All Commands"]]

    tab_width = Enum.find(candidates, &match?(%{id: {:option, :tab_width}}, &1))
    assert tab_width.group == "Options"
    assert tab_width.description == "tab_width"
    assert tab_width.annotation == "2"

    groups = candidates |> Enum.map(& &1.group) |> Enum.dedup()
    assert groups == ["Commands", "Options"]
  end
end
