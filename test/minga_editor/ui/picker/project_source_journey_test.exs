defmodule MingaEditor.UI.Picker.ProjectSourceJourneyTest do
  @moduledoc """
  `SPC p p` in the running editor, against the editor's own project service: with no known projects the picker is a list whose rows run Add a folder and Open a file by key or click and whose footer teaches `esc`, and with known projects it filters and switches as before.
  """

  use Minga.Test.EditorCase, async: true

  alias Minga.Config.Options
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.RenderModel.UI.PickerBuilder
  alias MingaEditor.UI.Picker

  setup do
    options = start_supervised!({Options, name: nil})
    {:ok, false} = Options.set(options, :persist_known_projects, false)
    {:ok, false} = Options.set(options, :persist_recent_files, false)

    project =
      start_supervised!(
        {Minga.Project,
         name: nil, subscribe: false, command_frecency: %{}, options_server: options},
        id: make_ref()
      )

    %{project: project}
  end

  # A profile that has never opened a project: the home is outside a project and lists none.
  defp start_home(ctx) do
    start_editor("",
      empty: true,
      project_server: ctx.project,
      home: [place: :outside, recents: [], git: nil, project_visits: []]
    )
  end

  defp open_switcher(editor), do: send_keys_sync(editor, "<Space>pp")

  defp selected_label(editor), do: Picker.selected_item(picker_state(editor)).label

  defp hints(editor),
    do:
      editor
      |> editor_state()
      |> Context.from_editor_state()
      |> PickerBuilder.build()
      |> Map.fetch!(:hints)

  defp modal(editor),
    do: MingaEditor.State.ModalOverlay.tag(editor_state(editor).shell_runtime.state.modal)

  defp prompt_label(editor) do
    {:prompt, %{prompt_ui: %{handler: handler}}} = editor_state(editor).shell_runtime.state.modal
    handler.label()
  end

  # Activates a row the way a native frontend's click does: by the generation and id it was offered with.
  defp click_row(editor, label) do
    offer = modal_picker!(editor).picker_ui.activation_offer

    {id, _index, _item} =
      Enum.find(offer.items, fn {_id, _index, item} -> item.label == label end)

    send_gui_action(editor, {:picker_item_activate, offer.generation, id})
  end

  # The home as the user left it: no modal, the keyboard on the home, and the home's own selection.
  defp home(editor) do
    state = editor_state(editor)
    {modal(editor), MingaEditor.FocusOwner.derive(state), state.workspace.launchpad}
  end

  describe "with no known projects" do
    test "the picker opens on Add a folder, then Open a file, and teaches its list keys and esc",
         ctx do
      editor = start_home(ctx)
      open_switcher(editor)

      picker = picker_state(editor)
      assert picker.title == "Switch project"
      assert picker.empty.title == "No projects yet."

      assert Enum.map(picker.filtered, &{&1.label, &1.annotation}) == [
               {"Add a folder", "SPC p a"},
               {"Open a file", "SPC f f"}
             ]

      assert selected_label(editor) == "Add a folder"
      assert Picker.list_keys?(picker)
      assert hints(editor) == [{"j k", "move"}, {"↩", "run"}, {"esc", "close"}]
    end

    test "↩ on Add a folder asks for the folder, and esc there returns to the same home", ctx do
      editor = start_home(ctx)
      before = home(editor)
      assert {:none, %{surface: :empty_state}, _launchpad} = before
      open_switcher(editor)
      send_keys_sync(editor, "<CR>")

      assert modal(editor) == :prompt
      assert prompt_label(editor) == "Add project: "

      send_keys_sync(editor, "<Esc>")
      assert home(editor) == before
      assert Minga.Project.known_projects(ctx.project) == []
    end

    test "a click on Add a folder runs the same prompt as ↩", ctx do
      editor = start_home(ctx)
      open_switcher(editor)
      click_row(editor, "Add a folder")

      assert modal(editor) == :prompt
      assert prompt_label(editor) == "Add project: "
    end

    test "j then ↩ and a click on Open a file both open Find file", ctx do
      for run <- [&send_keys_sync(&1, "j<CR>"), &click_row(&1, "Open a file")] do
        editor = start_home(ctx)
        open_switcher(editor)
        run.(editor)

        assert picker_state(editor).title == "Find file"
      end
    end

    test "esc and q both close the picker back to the home", ctx do
      for key <- ["<Esc>", "q"] do
        editor = start_home(ctx)
        before = home(editor)
        open_switcher(editor)
        send_keys_sync(editor, key)
        assert home(editor) == before
      end
    end

    test "q keeps recording a macro in an ordinary file", ctx do
      editor = start_editor("text", project_server: ctx.project, rendering: :disabled)
      send_keys_sync(editor, "qa")
      assert MingaEditor.Editing.macro_recording?(editor_state(editor)) == {true, "a"}
    end
  end

  describe "with known projects" do
    setup %{project: project} do
      dir = Minga.Test.TempDir.create!()
      roots = for name <- ["alpha", "bravo"], do: Path.join(dir, name)
      Enum.each(roots, &File.mkdir_p!/1)
      Enum.each(roots, &Minga.Project.add(project, &1))
      known = Minga.Project.known_projects(project)
      %{roots: roots, known: known}
    end

    test "the list shows the editor's projects and filters them as typed", ctx do
      editor = start_home(ctx)
      open_switcher(editor)

      picker = picker_state(editor)
      assert picker.empty == nil
      assert Enum.sort(Enum.map(picker.filtered, & &1.label)) == ["alpha", "bravo"]
      refute Picker.list_keys?(picker)

      send_keys_sync(editor, "brav")
      assert Enum.map(picker_state(editor).filtered, & &1.label) == ["bravo"]
      assert selected_label(editor) == "bravo"
      assert Minga.Project.known_projects(ctx.project) == ctx.known
    end

    test "SPC p d lists the editor's projects and removes the confirmed one from the same service",
         ctx do
      editor = start_home(ctx)
      send_keys_sync(editor, "<Space>pd")

      assert Enum.sort(Enum.map(picker_state(editor).filtered, & &1.label)) == ["alpha", "bravo"]

      send_keys_sync(editor, "brav<CR>")
      assert modal(editor) == :prompt
      send_keys_sync(editor, "yes<CR>")

      assert Enum.map(Minga.Project.known_projects(ctx.project), &Path.basename/1) == ["alpha"]
    end
  end
end
