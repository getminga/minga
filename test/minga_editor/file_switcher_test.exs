defmodule MingaEditor.FileSwitcherTest do
  @moduledoc """
  The `SPC ,` switcher and pins in the running editor: the switcher lists Pinned, Changed and Recent sections, `⌃T` pins the highlighted file, `SPC 1` to `SPC 4` open the pins in order and say so when a slot is empty, and pins come back after a restart.
  """

  use Minga.Test.EditorCase, async: true

  alias Minga.Test.Call
  alias MingaEditor.Handlers.SessionHandler
  alias MingaEditor.Shell.Traditional.{ActMenu, ActMenuWorkflow}
  alias MingaEditor.State.Pins
  alias MingaEditor.Layout
  alias MingaEditor.RenderModel.UI.PickerBuilder
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.UI.Picker
  alias MingaEditor.UI.Picker.ProjectFileCandidate
  alias MingaEditor.UI.Picker.SwitcherSections

  defmodule FixtureFileFind do
    @moduledoc false

    alias Minga.Project.{FileFind, Root, SlowFileFind}

    @spec start(Root.t(), pid()) :: {:ok, pid()}
    defdelegate start(root, owner), to: SlowFileFind

    @spec cancel(pid()) :: :ok
    defdelegate cancel(worker), to: SlowFileFind

    @spec skips_ignored?(Root.t()) :: boolean()
    defdelegate skips_ignored?(root), to: SlowFileFind

    @spec list_files(Root.t(), [FileFind.option()]) :: FileFind.result()
    def list_files(%Root{path: root}, include_ignored: true) do
      if File.dir?(root),
        do: {:ok, paths(root)},
        else: {:error, "Project folder disappeared"}
    end

    @spec paths(String.t()) :: [String.t()]
    def paths(root) do
      root
      |> Path.join("**/*")
      |> Path.wildcard()
      |> Enum.filter(&File.regular?/1)
      |> Enum.map(&Path.relative_to(&1, root))
    end
  end

  setup do
    dir = Minga.Test.TempDir.create!()
    root = Path.join(dir, "project")
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "mix.exs"), "defmodule P.MixProject do\nend\n")
    File.write!(Path.join(root, "lib/a.ex"), "alpha\n")
    File.write!(Path.join(root, "lib/b.ex"), "bravo\n")
    {:ok, root} = Minga.Project.Root.canonical_path(root)
    %{root: root, sessions: Path.join(Path.dirname(root), "sessions")}
  end

  defp open_project(ctx, opts \\ []) do
    project =
      start_supervised!(
        {Minga.Project,
         name: nil,
         subscribe: false,
         command_frecency: %{},
         startup_directory: ctx.root,
         file_find_module: FixtureFileFind},
        id: make_ref()
      )

    %{rebuild_pid: worker} = Call.state(project)
    :ok = Minga.Project.SlowFileFind.complete(worker, {:ok, FixtureFileFind.paths(ctx.root)})

    editor =
      start_editor(
        "",
        Keyword.merge(
          [
            empty: true,
            project_root: ctx.root,
            project_server: project,
            session_dir: ctx.sessions,
            home: [place: :project, recents: [], git: nil],
            rendering: :disabled
          ],
          opts
        )
      )

    wait_until(
      editor,
      fn _state ->
        match?(
          %Minga.Project.WorkspaceSnapshot{rebuilding?: false},
          Minga.Project.snapshot(project)
        )
      end,
      observe: [project]
    )

    editor
  end

  defp path(ctx, relative), do: Path.join(ctx.root, relative)

  defp open_file(editor, path) do
    :ok = MingaEditor.open_file(editor.editor, path)
  end

  defp open_switcher(editor) do
    send_keys_sync(editor, "<Space>,")
    await_picker_fetch(editor)
  end

  # The switcher's section rows, as {section, file, annotation}; the project's other files are left out.
  defp section_rows(editor) do
    for %{id: {:file, path}, group: group, annotation: annotation} <- picker_state(editor).items,
        group != "Files",
        do: {group, Path.basename(path), annotation}
  end

  # Activates a row the way a native frontend's click does: by the generation and id it was offered with.
  defp click_row(editor, label) do
    offer = modal_picker!(editor).picker_ui.activation_offer

    {id, _index, _item} =
      Enum.find(offer.items, fn {_id, _index, item} -> item.label == label end)

    send_gui_action_sync(editor, {:picker_item_activate, offer.generation, id})
  end

  defp active_path(editor),
    do: Minga.Buffer.file_path(editor_state(editor).workspace.buffers.active)

  # Moves the selection down to the switcher's row for `name`.
  defp highlight(editor, name) do
    index =
      Enum.find_index(picker_state(editor).items, fn
        %{id: {:file, path}} -> Path.basename(path) == name
        _other -> false
      end)

    for _ <- 1..index//1, do: send_keys_sync(editor, "<C-j>")
  end

  test "leader and mode-pill switcher cover a drawer, restoring the same diagnostics offer",
       ctx do
    editor = open_project(ctx, rendering: :enabled)
    open_file(editor, path(ctx, "lib/a.ex"))
    send_keys_sync(editor, "<Space>cx")
    send_keys_sync(editor, "j")
    state = editor_state(editor)
    drawer = state.shell_runtime.state.diagnostics_drawer
    layout = Layout.GUI.compute(state)
    assert {offer, {}} = MingaEditor.Shell.Traditional.DiagnosticsDrawer.publication(drawer)
    assert offer > 0
    assert {_, _, _, 1} = MingaEditor.Shell.Traditional.DiagnosticsDrawer.recovery(drawer)
    assert layout.diagnostics_drawer != nil

    for open <- [
          fn -> open_switcher(editor) end,
          fn ->
            send_gui_action(editor, {:execute_command, "buffer_list"})
            await_picker_fetch(editor)
          end
        ] do
      open.()
      covered = editor_state(editor)
      assert Drawers.top(covered.shell_runtime.state.drawers) == :switcher
      assert covered.shell_runtime.state.diagnostics_drawer == drawer
      assert Layout.GUI.compute(covered).diagnostics_drawer == nil
      assert elem(Layout.GUI.compute(covered).editor_area, 3) > elem(layout.editor_area, 3)

      assert %Minga.RenderModel.UI.Picker{presentation: :switcher, has_preview?: false} =
               PickerBuilder.build(Context.from_editor_state(covered))

      send_keys_sync(editor, "<Esc>")
      restored = editor_state(editor)
      assert Drawers.focused?(restored.shell_runtime.state.drawers, :diagnostics)
      assert restored.shell_runtime.state.diagnostics_drawer == drawer
      assert Layout.GUI.compute(restored).diagnostics_drawer == layout.diagnostics_drawer
      refute picker_open?(editor)
    end

    open_switcher(editor)
    send_keys_sync(editor, "no-such-file")
    assert PickerBuilder.build(Context.from_editor_state(editor_state(editor))).empty != nil
    send_keys_sync(editor, "<Esc>")
    restored = editor_state(editor)
    assert Drawers.focused?(restored.shell_runtime.state.drawers, :diagnostics)
    assert restored.shell_runtime.state.diagnostics_drawer == drawer
    refute picker_open?(editor)

    # The widened scan replaces the picker but must keep the covered drawer.
    open_switcher(editor)
    send_keys_sync(editor, "no-such-file")
    click_row(editor, "Search ignored files too")
    await_picker_fetch(editor)
    widened = editor_state(editor)
    assert Drawers.top(widened.shell_runtime.state.drawers) == :switcher

    assert PickerBuilder.build(Context.from_editor_state(widened)).empty.why =~
             "ignored files included"

    send_keys_sync(editor, "<Esc>")
    rescanned = editor_state(editor)
    assert Drawers.focused?(rescanned.shell_runtime.state.drawers, :diagnostics)
    assert rescanned.shell_runtime.state.diagnostics_drawer == drawer
    refute picker_open?(editor)

    send_keys_sync(editor, "<Space><Space>")
    await_picker_fetch(editor)
    popup = editor_state(editor)
    assert Drawers.top(popup.shell_runtime.state.drawers) == :diagnostics

    assert %Minga.RenderModel.UI.Picker{presentation: :popup, has_preview?: true} =
             PickerBuilder.build(Context.from_editor_state(popup))

    send_keys_sync(editor, "<Esc>")
    assert editor_state(editor).shell_runtime.state.diagnostics_drawer == drawer
  end

  test "an output drawer reappears with its reading position and a fresh control offer", ctx do
    editor = open_project(ctx, rendering: :enabled)
    open_file(editor, path(ctx, "lib/a.ex"))

    for text <- ["Older switcher message", "Newer switcher message"] do
      Minga.Events.broadcast(
        :log_message,
        %Minga.Events.LogMessageEvent{text: text, level: :warning},
        editor.events_registry
      )
    end

    entries = message_store_entries(editor)
    anchor = Enum.find(entries, &(&1.text == "Older switcher message")).id
    selected = Enum.find(entries, &(&1.text == "Newer switcher message")).id
    send_keys_sync(editor, "<Space>bm")
    assert %{offer: offer} = output_drawer(editor)

    send_gui_action(
      editor,
      {:surface_action_payload, 2, offer, "observe_viewport", anchor, 0, ""}
    )

    send_keys_sync(editor, "H")
    send_gui_action(editor, {:surface_action, 2, offer, "select", selected})
    assert %{anchor_id: ^anchor, selected_id: ^selected, follow: false} = output_drawer(editor)

    open_switcher(editor)
    assert output_drawer(editor) == nil
    send_keys_sync(editor, "<Esc>")

    assert %{
             offer: restored,
             anchor_id: ^anchor,
             selected_id: ^selected,
             follow: false,
             focused: true
           } = output_drawer(editor)

    refute restored == offer
    send_gui_action(editor, {:surface_action, 2, offer, "close", 0})
    assert %{offer: ^restored} = output_drawer(editor)

    open_switcher(editor)
    send_keys_sync(editor, "b.ex<CR>")
    assert active_path(editor) == path(ctx, "lib/b.ex")

    assert %{
             offer: activated,
             anchor_id: ^anchor,
             selected_id: ^selected,
             follow: false
           } = output_drawer(editor)

    refute activated in [offer, restored]
    send_gui_action(editor, {:surface_action, 2, restored, "close", 0})
    assert %{offer: ^activated} = output_drawer(editor)
  end

  test "opening a switcher row in a split preserves the original file in the other pane", ctx do
    editor = open_project(ctx)
    open_file(editor, path(ctx, "lib/a.ex"))
    open_switcher(editor)
    send_keys_sync(editor, "b.ex")
    assert active_path(editor) == path(ctx, "lib/a.ex")
    send_keys_sync(editor, "<C-v>")
    refute picker_open?(editor)
    assert active_path(editor) == path(ctx, "lib/b.ex")
    assert window_count(editor) == 2

    assert [{_, %{content: {:buffer, pid}}}] =
             editor_state(editor).workspace.windows.map
             |> Map.delete(active_window_id(editor))
             |> Map.to_list()

    assert Minga.Buffer.file_path(pid) == path(ctx, "lib/a.ex")
  end

  test "same-named project files open in the focused split by key and pointer", ctx do
    api = path(ctx, "apps/api/config/settings.txt")
    web = path(ctx, "apps/web/config/settings.txt")
    edge = path(ctx, "apps/edge/config/settings.txt")

    for {file, label} <- [{api, "api"}, {web, "web"}, {edge, "edge"}] do
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, "#{label} original\n")
    end

    editor = open_project(ctx)
    open_file(editor, api)
    sibling = active_window_id(editor)
    send_keys_sync(editor, ":vsplit<CR><Space>wl")
    focused = active_window_id(editor)
    assert sibling != focused

    open_switcher(editor)
    send_keys_sync(editor, "apps/web/config/settings.txt")
    assert active_path(editor) == api
    send_keys_sync(editor, "<CR>")
    assert active_path(editor) == web
    assert active_window_id(editor) == focused
    send_keys_sync(editor, "A by key<Esc>:w<CR>")
    assert File.read!(web) == "web original by key\n"
    assert File.read!(api) == "api original\n"

    open_file(editor, api)
    assert active_path(editor) == api
    assert active_window_id(editor) == focused
    send_gui_action_sync(editor, {:execute_command, "buffer_list"})
    await_picker_fetch(editor)
    send_keys_sync(editor, "settings.txt")
    offer = modal_picker!(editor).picker_ui.activation_offer

    {id, _, _} =
      Enum.find(offer.items, fn
        {_, _, %{id: %ProjectFileCandidate{path: "apps/edge/config/settings.txt"}}} -> true
        _other -> false
      end)

    send_gui_action_sync(editor, {:picker_item_activate, offer.generation, id})
    assert active_path(editor) == edge
    assert active_window_id(editor) == focused
    assert window_count(editor) == 2
    send_keys_sync(editor, "A edited<Esc>:w<CR>")
    assert File.read!(edge) == "edge original edited\n"
    assert File.read!(api) == "api original\n"
    assert File.read!(web) == "web original by key\n"
    assert %{content: {:buffer, pid}} = editor_state(editor).workspace.windows.map[sibling]
    assert Minga.Buffer.file_path(pid) == api
  end

  describe "a rooted no-match" do
    setup ctx do
      editor = open_project(ctx)
      # Written after the inventory, as a file the ignore rules leave out of it.
      ignored = path(ctx, "generated/chrome_stat_test.ex")
      File.mkdir_p!(Path.dirname(ignored))
      File.write!(ignored, "ignored\n")
      open_file(editor, path(ctx, "lib/a.ex"))
      open_switcher(editor)
      send_keys_async(editor, "chrome_stat_test")
      %{editor: editor, ignored: ignored}
    end

    test "keyboard and pointer Create use the named path below the current file", ctx do
      assert modal_picker!(ctx.editor).picker_ui.load_status == :ready
      assert picker_state(ctx.editor).query == "chrome_stat_test"
      model = PickerBuilder.build(Context.from_editor_state(editor_state(ctx.editor)))
      assert model.presentation == :switcher
      assert model.filtered_count == 0
      refute model.has_preview?
      assert model.empty.title =~ "Nothing matches"

      assert Enum.map(model.items, & &1.label) == [
               "Create lib/chrome_stat_test",
               "Search the project for chrome_stat_test",
               "Search ignored files too"
             ]

      send_keys_sync(ctx.editor, "<CR>")
      created = path(ctx, "lib/chrome_stat_test")
      assert File.regular?(created)
      assert active_path(ctx.editor) == created
      refute File.exists?(path(ctx, "chrome_stat_test"))

      open_switcher(ctx.editor)
      send_keys_sync(ctx.editor, "chrome_pointer_test")
      click_row(ctx.editor, "Create lib/chrome_pointer_test")
      clicked = path(ctx, "lib/chrome_pointer_test")
      assert File.regular?(clicked)
      assert active_path(ctx.editor) == clicked
      refute File.exists?(path(ctx, "chrome_pointer_test"))
    end

    test "clicking Search the project searches for the query", ctx do
      click_row(ctx.editor, "Search the project for chrome_stat_test")
      await_picker_fetch(ctx.editor)

      assert %{source: MingaEditor.UI.Picker.ProjectSearchSource, context: context} =
               modal_picker!(ctx.editor).picker_ui

      assert context.project_query == "chrome_stat_test"
    end

    test "a wider scan finds ignored files and does not offer another scan on a miss", ctx do
      send_keys_sync(ctx.editor, "<C-j><C-j><CR>")
      await_picker_fetch(ctx.editor)
      assert picker_state(ctx.editor).query == "chrome_stat_test"

      assert [%{id: candidate}] = picker_state(ctx.editor).filtered
      assert SwitcherSections.candidate_path(candidate) == ctx.ignored

      send_keys_sync(ctx.editor, "_nope")
      model = PickerBuilder.build(Context.from_editor_state(editor_state(ctx.editor)))
      assert model.empty.why =~ ~r/^Searched 4 files in this project, ignored files included\./
      assert model.empty.why =~ "Root: #{ctx.root}"

      assert Enum.map(model.items, & &1.label) == [
               "Create lib/chrome_stat_test_nope",
               "Search the project for chrome_stat_test_nope"
             ]

      send_keys_sync(ctx.editor, "<BS><BS><BS><BS><BS><CR>")
      assert active_path(ctx.editor) == ctx.ignored
    end

    test "a rescan that fails says so with its reason instead of claiming the list is not ready",
         ctx do
      # The root disappears before the wider scan, so the scan itself fails.
      File.rename!(ctx.root, ctx.root <> ".gone")
      on_exit(fn -> File.rename(ctx.root <> ".gone", ctx.root) end)
      send_keys_sync(ctx.editor, "<C-j><C-j><CR>")
      await_picker_fetch(ctx.editor)
      assert picker_state(ctx.editor).query == "chrome_stat_test"

      model = PickerBuilder.build(Context.from_editor_state(editor_state(ctx.editor)))
      [failure, listed, root_line] = String.split(model.empty.why, "\n")
      assert failure == "Could not search ignored files: Project folder disappeared"
      assert listed =~ ~r/^Searched \d+ listed files? only\.$/
      assert root_line == "Root: #{ctx.root}"
      refute model.empty.why =~ "not ready"

      # No rescan row loops back, and with the root gone the refused Create is not offered.
      assert Enum.map(model.items, & &1.label) == ["Search the project for chrome_stat_test"]
    end

    test "Create says Open when the named file already exists", ctx do
      File.write!(path(ctx, "lib/chrome_stat_test"), "already here\n")
      send_keys_sync(ctx.editor, "<BS>t")
      model = PickerBuilder.build(Context.from_editor_state(editor_state(ctx.editor)))
      assert hd(model.items).label == "Open lib/chrome_stat_test"
      assert hd(model.items).annotation == "existing file"
      send_keys_sync(ctx.editor, "<CR>")
      assert File.read!(path(ctx, "lib/chrome_stat_test")) == "already here\n"
      assert active_path(ctx.editor) == path(ctx, "lib/chrome_stat_test")
    end
  end

  test "a standalone file stays available and an unmatched query offers to open a project", ctx do
    standalone = Path.join(Path.dirname(ctx.root), "standalone.txt")
    File.write!(standalone, "standalone\n")

    project =
      start_supervised!({Minga.Project, name: nil, subscribe: false, command_frecency: %{}},
        id: make_ref()
      )

    editor =
      start_editor("standalone\n",
        file_path: standalone,
        project_server: project,
        rendering: :enabled
      )

    open_switcher(editor)
    assert modal_picker!(editor).picker_ui.load_status == :ready
    assert {"Recent", "standalone.txt", _age} = List.first(section_rows(editor))
    assert notice_message(editor) =~ "Open a folder or switch project."

    send_keys_sync(editor, "no-such-file.txt")
    model = PickerBuilder.build(Context.from_editor_state(editor_state(editor)))
    assert model.presentation == :switcher
    assert model.filtered_count == 0
    assert model.empty.title =~ "Nothing matches"
    assert model.empty.why =~ "Open a folder or switch project."
    assert Enum.map(model.items, & &1.label) == ["Open a folder", "Switch project"]

    send_keys_sync(editor, "<CR>")

    assert {:prompt, %{prompt_ui: %{handler: MingaEditor.UI.Prompt.ProjectAdd}}} =
             editor_state(editor).shell_runtime.state.modal

    assert active_path(editor) == standalone
  end

  test "the switcher lists pinned, changed and recent files and supports both pin controls",
       ctx do
    editor = open_project(ctx, rendering: :enabled)
    open_file(editor, path(ctx, "mix.exs"))
    open_file(editor, path(ctx, "lib/a.ex"))
    open_file(editor, path(ctx, "lib/b.ex"))
    Minga.Buffer.insert_text(editor_state(editor).workspace.buffers.active, "edited ")
    open_switcher(editor)
    highlight(editor, "a.ex")

    send_keys_sync(editor, "<C-t>")
    await_picker_fetch(editor)

    assert notice_message(editor) == "Pinned a.ex: SPC 1"

    assert [
             {"Pinned", "a.ex", "SPC 1"},
             {"Changed", "b.ex", "unsaved"},
             {"Recent", "mix.exs", _age}
           ] = section_rows(editor)

    assert Pins.paths(editor_state(editor).pins) == [path(ctx, "lib/a.ex")]

    send_keys_sync(editor, "<C-t>")
    await_picker_fetch(editor)
    assert notice_message(editor) == "Unpinned a.ex"
    assert Pins.paths(editor_state(editor).pins) == []
    assert Enum.any?(section_rows(editor), &match?({"Recent", "a.ex", _age}, &1))
    assert picker_state(editor).title == "Find file"

    assert %{id: {:file, selected}} = Picker.selected_item(picker_state(editor))
    assert selected == path(ctx, "lib/a.ex")

    send_keys_sync(editor, "<C-.>")
    offer = editor |> editor_state() |> ActMenuWorkflow.current() |> ActMenu.model()
    pin = Enum.find(offer.rows, &(&1.label == "Pin"))
    send_gui_action(editor, {:act_menu_action, offer.id, pin.id})
    await_picker_fetch(editor)

    assert ActMenuWorkflow.current(editor_state(editor)) == nil
    assert {:picker, _} = editor_state(editor).shell_runtime.state.modal
    assert notice_message(editor) == "Pinned a.ex: SPC 1"
    assert Pins.paths(editor_state(editor).pins) == [path(ctx, "lib/a.ex")]
    assert Enum.any?(section_rows(editor), &match?({"Pinned", "a.ex", "SPC 1"}, &1))

    send_keys_sync(editor, "<C-.>")
    offer = editor |> editor_state() |> ActMenuWorkflow.current() |> ActMenu.model()
    copy_rel = Enum.find(offer.rows, &(&1.label == "Copy relative path"))
    Mox.stub(Minga.Clipboard.Mock, :write, fn _ -> :ok end)
    send_gui_action(editor, {:act_menu_action, offer.id, copy_rel.id})

    assert ActMenuWorkflow.current(editor_state(editor)) == nil
    assert {:picker, _} = editor_state(editor).shell_runtime.state.modal
    assert notice_message(editor) =~ "Copied "
  end

  test "pins belong to the project and come back after a restart", ctx do
    editor = open_project(ctx)
    open_file(editor, path(ctx, "lib/b.ex"))
    open_switcher(editor)
    highlight(editor, "b.ex")
    send_keys_sync(editor, "<C-t>")
    send_keys_sync(editor, "<Esc>")
    open_file(editor, path(ctx, "lib/a.ex"))

    :ok = SessionHandler.save_now(editor_state(editor))

    restarted = open_project(ctx)
    wait_until(restarted, &match?([_, _], &1.workspace.buffers.list), message: "no restore")
    assert active_path(restarted) == path(ctx, "lib/a.ex")

    send_keys_sync(restarted, "<Space>1")
    assert active_path(restarted) == path(ctx, "lib/b.ex")

    send_keys_sync(restarted, "<Space>2")
    assert active_path(restarted) == path(ctx, "lib/b.ex")
    assert notice_message(restarted) =~ "No file is pinned at SPC 2"
  end
end
