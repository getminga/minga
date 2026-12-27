defmodule MingaEditor.UI.Picker.PickerActMenusTest do
  use ExUnit.Case, async: true

  alias Minga.Project
  alias Minga.Project.Root
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Frontend.Emit.Context, as: EmitContext
  alias MingaEditor.PickerUI
  alias MingaEditor.PromptUI
  alias MingaEditor.RenderModel.UI.PickerBuilder
  alias MingaEditor.Shell.Traditional.ActMenu
  alias MingaEditor.Shell.Traditional.ActMenuWorkflow
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.State.ModalOverlay.Picker, as: PickerPayload
  alias MingaEditor.State.Picker, as: PickerState
  alias MingaEditor.UI.Picker
  alias MingaEditor.UI.Picker.AgentChangesSource
  alias MingaEditor.UI.Picker.AgentDraftAttachmentSource
  alias MingaEditor.UI.Picker.AgentRetainedOutputSource
  alias MingaEditor.UI.Picker.AgentSessionSource
  alias MingaEditor.UI.Picker.BufferAllSource
  alias MingaEditor.UI.Picker.BufferSource
  alias MingaEditor.UI.Picker.CodeActionSource
  alias MingaEditor.UI.Picker.CommandSource
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.DirectorySource
  alias MingaEditor.UI.Picker.ExtensionSource
  alias MingaEditor.UI.Picker.FileSource
  alias MingaEditor.UI.Picker.FilesystemCandidate
  alias MingaEditor.UI.Picker.HelpSource
  alias MingaEditor.UI.Picker.IndentOptionSource
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.JumpListSource
  alias MingaEditor.UI.Picker.LanguageSource
  alias MingaEditor.UI.Picker.LocationSource
  alias MingaEditor.UI.Picker.OptionSource
  alias MingaEditor.UI.Picker.ProjectFileCandidate
  alias MingaEditor.UI.Picker.ProjectRemoveSource
  alias MingaEditor.UI.Picker.ProjectSearchSource
  alias MingaEditor.UI.Picker.ProjectSource
  alias MingaEditor.UI.Picker.RecentFileSource
  alias MingaEditor.UI.Picker.RemoteServerSource
  alias MingaEditor.UI.Picker.Source
  alias MingaEditor.UI.Picker.Sources.Diagnostics
  alias MingaEditor.UI.Picker.SwitcherSections
  alias MingaEditor.UI.Picker.SwitcherSource
  alias MingaEditor.UI.Picker.SymbolSource
  alias MingaEditor.UI.Picker.ThemeSource
  alias MingaEditor.UI.Picker.ThinkingLevelSource
  alias MingaEditor.UI.Picker.TodoSearchSource
  alias MingaEditor.UI.Picker.WorkspaceSymbolSource
  alias MingaEditor.UI.Prompt.ProjectRemoveConfirm
  alias MingaEditor.RenderPipeline.TestHelpers

  @ctrl MingaEditor.Input.mod_ctrl()

  defp open_custom_picker(state, source, items) do
    picker_state =
      %PickerState{picker: Picker.new(items, title: Source.title(source)), source: source}
      |> PickerState.begin_query_session()

    ModalWorkflow.open(state, {:picker, PickerPayload.new(picker_state)})
  end

  defp build_picker_model(state) do
    state
    |> EmitContext.from_editor_state()
    |> PickerBuilder.build()
  end

  describe "ProjectSource (SPC p p)" do
    test "displays ~-collapsed paths, marks the active project, and uses switch as confirm verb" do
      dir = Minga.Test.TempDir.create!()
      on_exit(fn -> File.rm_rf!(dir) end)
      project_a = Path.join(dir, "alpha")
      project_b = Path.join(dir, "beta")
      File.mkdir_p!(project_a)
      File.mkdir_p!(project_b)

      options = start_supervised!({Minga.Config.Options, name: nil})
      {:ok, false} = Minga.Config.Options.set(options, :persist_known_projects, false)

      server =
        start_supervised!(
          {Project, name: nil, subscribe: false, command_frecency: %{}, options_server: options},
          id: make_ref()
        )

      {:ok, root_a} = Root.directory(project_a)
      {:ok, root_b} = Root.directory(project_b)
      :ok = Project.add(server, root_a.path)
      :ok = Project.add(server, root_b.path)

      base = TestHelpers.base_state()

      state = %{
        base
        | interaction: %{base.interaction | project_server: server},
          frontend: %{
            base.frontend
            | capabilities: Capabilities.for_backend(:gui)
          }
      }

      ctx = %{Context.from_editor_state(state) | project_root: root_b.path}
      items = ProjectSource.candidates(ctx)

      assert [active_item, other_item] = items
      assert active_item.id == root_b.path
      assert active_item.active == true
      assert active_item.group == "Active project"
      assert other_item.id == root_a.path
      assert other_item.active == false
      assert other_item.group == "Other projects"

      assert ProjectSource.collapse_home("/Users/alice/code/minga", "/Users/alice") ==
               "~/code/minga"

      assert ProjectSource.collapse_home("/Users/alice", "/Users/alice") == "~"
      assert ProjectSource.collapse_home("/opt/minga", "/Users/alice") == "/opt/minga"
      assert Source.confirm_word(ProjectSource) == "switch"

      opened = open_custom_picker(state, ProjectSource, items)
      model = build_picker_model(opened)
      assert {"↩", "switch"} in model.hints
      assert {"⌃.", "actions"} in model.hints
    end

    test "offers file-location actions only on macOS and omits them on GTK and TUI" do
      dir = Minga.Test.TempDir.create!()
      on_exit(fn -> File.rm_rf!(dir) end)
      project_a = Path.join(dir, "alpha")
      File.mkdir_p!(project_a)

      options = start_supervised!({Minga.Config.Options, name: nil})
      {:ok, false} = Minga.Config.Options.set(options, :persist_known_projects, false)

      server =
        start_supervised!(
          {Project, name: nil, subscribe: false, command_frecency: %{}, options_server: options},
          id: make_ref()
        )

      {:ok, root_a} = Root.directory(project_a)
      :ok = Project.add(server, root_a.path)

      base = TestHelpers.base_state()

      for {backend, expect_native?} <- [{:gui, true}, {:gtk, false}, {:tui, false}] do
        caps = Capabilities.for_backend(backend)
        assert Capabilities.supports_file_location_actions?(caps) == expect_native?

        state = %{
          base
          | interaction: %{base.interaction | project_server: server},
            frontend: %{base.frontend | capabilities: caps}
        }

        [item] = ProjectSource.candidates(Context.from_editor_state(state))
        actions = ProjectSource.actions(item)
        action_ids = Enum.map(actions, &elem(&1, 1))

        assert :reveal in action_ids == expect_native?, inspect(backend)
        assert :terminal in action_ids == expect_native?, inspect(backend)
      end

      mac_gui =
        ProjectSource.project_actions(file_location_actions?: true, os_type: {:unix, :darwin})

      linux_gui =
        ProjectSource.project_actions(file_location_actions?: true, os_type: {:unix, :linux})

      tui =
        ProjectSource.project_actions(file_location_actions?: false, os_type: {:unix, :darwin})

      assert mac_gui == [
               {"Switch to project", :switch},
               {"Open project home", :open_home},
               {"Copy path", :copy_path},
               {"Reveal in Finder", :reveal},
               {"Open in Terminal", :terminal},
               {"Remove from known projects", :remove}
             ]

      assert Enum.member?(linux_gui, {"Reveal in File Manager", :reveal})
      assert Enum.member?(linux_gui, {"Open in Terminal", :terminal})

      assert tui == [
               {"Switch to project", :switch},
               {"Open project home", :open_home},
               {"Copy path", :copy_path},
               {"Remove from known projects", :remove}
             ]
    end

    test "opening Act Menu puts Switch first, Remove last (destructive, never preselected), and confirming removes from known projects without deleting files" do
      dir = Minga.Test.TempDir.create!()
      on_exit(fn -> File.rm_rf!(dir) end)
      project_a = Path.join(dir, "keep_me_on_disk")
      sentinel = Path.join(project_a, "README.md")
      File.mkdir_p!(project_a)
      File.write!(sentinel, "do not delete")

      options = start_supervised!({Minga.Config.Options, name: nil})
      {:ok, false} = Minga.Config.Options.set(options, :persist_known_projects, false)

      server =
        start_supervised!(
          {Project, name: nil, subscribe: false, command_frecency: %{}, options_server: options},
          id: make_ref()
        )

      {:ok, root_a} = Root.directory(project_a)
      :ok = Project.add(server, root_a.path)

      base = TestHelpers.base_state()

      state = %{
        base
        | interaction: %{base.interaction | project_server: server},
          frontend: %{
            base.frontend
            | capabilities: Capabilities.for_backend(:gui)
          }
      }

      item = %Item{id: root_a.path, label: "keep_me_on_disk", meta: %{gui?: true}}
      opened = open_custom_picker(state, ProjectSource, [item])
      menu_state = PickerUI.handle_key(opened, ?., @ctrl)
      menu = ActMenuWorkflow.current(menu_state) |> ActMenu.model()

      assert [%{label: "Switch to project", key: "↩"}] = menu.lead
      assert menu.selected == hd(menu.lead).id

      remove_row = List.last(menu.rows)
      assert remove_row.label == "Remove from known projects"
      assert remove_row.destructive? == true

      prompted = ActMenuWorkflow.click(menu_state, menu.id, remove_row.id)

      assert {:prompt, %{prompt_ui: %{handler: ProjectRemoveConfirm, context: %{path: path}}}} =
               prompted.shell_runtime.state.modal

      assert path == root_a.path

      {typed, _} = PromptUI.handle_key(prompted, ?y, 0)
      {confirmed, _} = PromptUI.handle_key(typed, 13, 0)
      refute root_a.path in Project.known_projects(server)
      assert File.exists?(sentinel)
      assert confirmed.shell_runtime.state.notice.message == "Removed project: #{root_a.path}"
    end
  end

  describe "single-action picker Act Menu suppression" do
    test "single-action pickers omit ⌃. actions and ignore ⌃. and right-click" do
      state = TestHelpers.base_state()

      for source <- [
            ThemeSource,
            LanguageSource,
            IndentOptionSource,
            OptionSource,
            ThinkingLevelSource,
            CodeActionSource,
            HelpSource
          ] do
        item = %Item{id: :one, label: "Item one"}
        opened = open_custom_picker(state, source, [item])
        model = build_picker_model(opened)

        refute Enum.any?(model.hints, &(elem(&1, 1) == "actions")),
               "#{inspect(source)} should omit actions hint, got #{inspect(model.hints)}"

        after_key = PickerUI.handle_key(opened, ?., @ctrl)
        assert ActMenuWorkflow.current(after_key) == nil, inspect(source)

        after_click =
          PickerUI.open_act_menu(opened, model.activation_generation, model.selected_item_id)

        assert ActMenuWorkflow.current(after_click) == nil, inspect(source)
      end
    end

    test "mixed pickers suppress Act Menu on single-action rows and offer it on multi-action rows" do
      state = TestHelpers.base_state()

      local_item = %Item{id: :local, label: "Local"}

      remote_item = %Item{
        id: {:remote, "basement"},
        label: "basement",
        meta: %{status: :connected}
      }

      remote_opened = open_custom_picker(state, RemoteServerSource, [local_item, remote_item])
      local_model = build_picker_model(remote_opened)
      refute Enum.any?(local_model.hints, &(elem(&1, 1) == "actions"))
      assert ActMenuWorkflow.current(PickerUI.handle_key(remote_opened, ?., @ctrl)) == nil

      moved = PickerUI.handle_key(remote_opened, ?j, @ctrl)
      remote_model = build_picker_model(moved)
      assert {"⌃.", "actions"} in remote_model.hints
      assert ActMenuWorkflow.current(PickerUI.handle_key(moved, ?., @ctrl)) != nil
    end
  end

  describe "SwitcherSource (SPC ,)" do
    test "shows ⌃. actions in header hints and offers Close buffer and Copy relative path" do
      state = TestHelpers.base_state(content: "hello")
      buf = state.workspace.buffers.active

      buf_item = %Item{id: {:buffer, buf}, label: "[no file]"}
      file_item = %Item{id: {:file, "/tmp/demo/lib/a.ex"}, label: "a.ex", group: "Recent"}

      pinned_item = %Item{
        id: {:file, "/tmp/demo/lib/b.ex"},
        label: "b.ex",
        group: SwitcherSections.pinned_group()
      }

      assert SwitcherSource.actions(buf_item) == [
               {"Open", :open},
               {"Open in a split", :open_split},
               {"Close buffer", :kill}
             ]

      assert SwitcherSource.actions(file_item) == [
               {"Open", :open},
               {"Open in a split", :open_split},
               {"Pin", :toggle_pin},
               {"Copy relative path", :copy_relative}
             ]

      assert SwitcherSource.actions(pinned_item) == [
               {"Open", :open},
               {"Open in a split", :open_split},
               {"Unpin", :toggle_pin},
               {"Copy relative path", :copy_relative}
             ]

      opened = open_custom_picker(state, SwitcherSource, [buf_item, file_item])
      model = build_picker_model(opened)
      assert model.presentation == :switcher
      assert {"⌃.", "actions"} in model.hints
    end

    test "Close buffer preserves dirty untitled buffers and closes clean buffers" do
      state = TestHelpers.base_state(content: "")
      dirty_buf = state.workspace.buffers.active
      :ok = Minga.Buffer.insert_text(dirty_buf, "unsaved draft text")
      assert Minga.Buffer.dirty?(dirty_buf)

      dirty_item = %Item{id: {:buffer, dirty_buf}, label: "[no file]"}
      after_dirty = SwitcherSource.on_action(:kill, dirty_item, state)

      assert Process.alive?(dirty_buf)
      assert dirty_buf in after_dirty.workspace.buffers.list
      assert Minga.Buffer.content(dirty_buf) == "unsaved draft text"

      assert after_dirty.shell_runtime.state.notice.message ==
               "Could not close buffer: save unsaved changes first"

      clean_state = TestHelpers.base_state(content: "clean")
      clean_buf = clean_state.workspace.buffers.active
      refute Minga.Buffer.dirty?(clean_buf)

      clean_item = %Item{id: {:buffer, clean_buf}, label: "[no file]"}
      after_clean = SwitcherSource.on_action(:kill, clean_item, clean_state)

      refute clean_buf in after_clean.workspace.buffers.list
    end
  end

  describe "confirm_word/0 propagation" do
    test "picker builder uses Source.confirm_word/2 instead of hardcoded branches" do
      state = TestHelpers.base_state()

      for {source, expected_word} <- [
            {ProjectSource, "switch"},
            {CommandSource, "run"},
            {ThemeSource, "apply"},
            {LanguageSource, "set"},
            {ProjectRemoveSource, "remove"},
            {OptionSource, "describe"},
            {HelpSource, "describe"},
            {BufferSource, "switch"},
            {FileSource, "open"},
            {LocationSource, "jump"},
            {JumpListSource, "jump"},
            {ProjectSearchSource, "jump"},
            {TodoSearchSource, "jump"},
            {Diagnostics, "jump"},
            {RemoteServerSource, "start"}
          ] do
        opened = open_custom_picker(state, source, [%Item{id: :one, label: "One"}])
        model = build_picker_model(opened)

        assert {"↩", expected_word} in model.hints,
               "expected #{inspect(source)} confirm hint to be #{expected_word}, got #{inspect(model.hints)}"
      end
    end

    test "wave-2 search, navigation, diagnostics, help, and remote server sources emit aligned_rail presentation metadata" do
      state = TestHelpers.base_state()

      for {source, expected_layout, expected_label_style, expected_word} <- [
            {LocationSource, :aligned_rail, :monospaced, "jump"},
            {JumpListSource, :aligned_rail, :monospaced, "jump"},
            {ProjectSearchSource, :aligned_rail, :monospaced, "jump"},
            {TodoSearchSource, :aligned_rail, :monospaced, "jump"},
            {HelpSource, :aligned_rail, :monospaced, "describe"},
            {Diagnostics, :aligned_rail, :proportional, "jump"},
            {RemoteServerSource, :aligned_rail, :proportional, "start"}
          ] do
        opened = open_custom_picker(state, source, [%Item{id: :one, label: "One"}])
        model = build_picker_model(opened)

        assert model.row_layout == expected_layout, inspect(source)
        assert model.label_style == expected_label_style, inspect(source)
        assert {"↩", expected_word} in model.hints, inspect(source)
      end
    end

    @tag :tmp_dir
    test "LocationSource and JumpListSource keep full paths and line numbers in search_text", %{
      tmp_dir: tmp_dir
    } do
      target_file = Path.join(tmp_dir, "lib/sample.ex")
      File.mkdir_p!(Path.dirname(target_file))
      File.write!(target_file, "line 1\nline 2\n  def sample, do: :ok\n")

      state = TestHelpers.base_state(content: "scratch")
      ctx = Context.from_editor_state(state)

      loc_ctx = %{
        ctx
        | picker_ui: %{
            context: %{
              locations: [{target_file, 2, 2, "  def sample, do: :ok"}],
              project_root: tmp_dir
            }
          }
      }

      assert [loc_item] = LocationSource.candidates(loc_ctx)
      assert loc_item.label == "lib/sample.ex:3:3"
      assert loc_item.description == "def sample, do: :ok"
      assert loc_item.search_text == "#{target_file}:3:3"

      buf = state.workspace.buffers.active
      :ok = Minga.Buffer.save_as(buf, target_file)
      jump_list = MingaEditor.JumpList.record(MingaEditor.JumpList.new(), buf, {2, 2})
      origin = Source.capture_origin(state)

      jump_ctx = %{
        ctx
        | picker_ui: %{context: %{origin: origin, history: jump_list}}
      }

      assert [jump_item] = JumpListSource.candidates(jump_ctx)
      assert jump_item.label == "sample.ex:3:3"
      assert jump_item.search_text == "#{target_file}:3:3"
    end
  end

  describe "item-level secondary actions across picker sources" do
    @tag :tmp_dir
    test "file, directory, buffer, search/location, and utility sources offer real secondary actions",
         %{tmp_dir: tmp_dir} do
      {:ok, root} = Root.directory(tmp_dir)
      {:ok, pfc} = ProjectFileCandidate.new(root, "lib/foo.ex", 1)
      file_item = %Item{id: pfc, label: "foo.ex", meta: %{pinned?: false}}
      pinned_file_item = %Item{id: pfc, label: "foo.ex", meta: %{pinned?: true}}

      assert FileSource.actions(file_item) == [
               {"Open", :open},
               {"Open in split", :open_split},
               {"Pin", :toggle_pin},
               {"Copy path", :copy_path},
               {"Copy relative path", :copy_relative}
             ]

      assert RecentFileSource.actions(pinned_file_item) == [
               {"Open", :open},
               {"Open in split", :open_split},
               {"Unpin", :toggle_pin},
               {"Copy path", :copy_path},
               {"Copy relative path", :copy_relative}
             ]

      fs_file = %Item{
        id: FilesystemCandidate.new(make_ref(), tmp_dir, Path.join(tmp_dir, "a.ex"), :file),
        label: "a.ex",
        meta: %{file_location_actions?: true}
      }

      dir_actions = DirectorySource.actions(fs_file)
      assert {"Open", :open} in dir_actions
      assert {"Open in split", :open_split} in dir_actions
      assert {"Copy path", :copy_path} in dir_actions
      assert {"Copy relative path", :copy_relative} in dir_actions
      assert Enum.any?(dir_actions, &(elem(&1, 1) == :reveal))

      gtk_fs_file = %{fs_file | meta: %{file_location_actions?: false}}
      refute Enum.any?(DirectorySource.actions(gtk_fs_file), &(elem(&1, 1) == :reveal))

      assert BufferSource.actions(%Item{id: {:buffer, self()}, label: "a.ex"}) == [
               {"Switch", :switch},
               {"Open in split", :open_split},
               {"Kill", :kill}
             ]

      assert BufferAllSource.actions(%Item{id: {:buffer, self()}, label: "a.ex"}) == [
               {"Switch", :switch},
               {"Open in split", :open_split},
               {"Kill", :kill}
             ]

      expected_loc = [
        {"Open", :open},
        {"Open in split", :open_split},
        {"Copy file:line", :copy_location}
      ]

      assert ProjectSearchSource.actions(%Item{id: %{file: "/a.ex", line: 1}, label: "a.ex:1"}) ==
               expected_loc

      assert LocationSource.actions(%Item{id: {"/a.ex", 0, 0}, label: "a.ex:1:1"}) == expected_loc

      assert TodoSearchSource.actions(%Item{id: %{path: "/a.ex", line: 3}, label: "a.ex:3"}) ==
               expected_loc

      assert WorkspaceSymbolSource.actions(%Item{id: {"/a.ex", 2, 0}, label: "Foo"}) ==
               expected_loc

      assert SymbolSource.actions(%Item{id: {{:origin, :m}, {4, 0}}, label: "bar"}) ==
               expected_loc

      assert JumpListSource.actions(%Item{id: {:origin, {self(), {1, 0}}}, label: "a.ex:2:1"}) ==
               expected_loc

      assert Diagnostics.actions(%Item{id: {self(), 1, 0}, label: "E 2:1"}) == expected_loc

      assert CommandSource.actions(%Item{id: :save, label: "Save"}) == [
               {"Run", :run},
               {"Copy command name", :copy_name}
             ]

      assert ExtensionSource.actions(%Item{id: :my_ext, label: "my_ext"}) == [
               {"Check for updates", :update},
               {"Open config", :open_config}
             ]

      assert AgentChangesSource.actions(%Item{id: "/a.ex", label: "a.ex"}) == [
               {"Review changes", :review},
               {"Open file", :open},
               {"Open in split", :open_split},
               {"Copy path", :copy_path}
             ]

      assert AgentDraftAttachmentSource.actions(%Item{
               id: {:page, {:new_task, make_ref()}, {make_ref(), 0, []}},
               label: "snap"
             }) == [{"Inspect snapshot", :inspect}, {"Remove attachment", :remove}]

      retained_item = %Item{
        id: {:copy, {:page, 0}},
        label: "Copy bytes",
        meta: %{
          source: %{reference: %{bytes: 100}, selection: {:page, 0}},
          copy: "hello",
          view: "hello"
        }
      }

      assert AgentRetainedOutputSource.actions(retained_item) == [
               {"Copy output", :copy},
               {"Open in scratch buffer", :open_buffer}
             ]
    end

    test "AgentSessionSource shares Sessions Sidebar actions, omits cross-project Review, and routes background live Rename/Archive to live origin" do
      local_session = %Item{
        id: {"s1", {:disk, nil}},
        label: "Fix auth",
        meta: %{
          session_action: %{
            session_id: "s1",
            title: "Fix auth",
            project: "minga",
            project_path: "/code/minga",
            cross_project?: false,
            archived?: false,
            unreviewed?: true
          }
        }
      }

      cross_session = %Item{
        id: {"s2", {:disk, nil}},
        label: "Update dotfiles",
        meta: %{
          session_action: %{
            session_id: "s2",
            title: "Update dotfiles",
            project: "dfiles",
            project_path: "/code/dfiles",
            cross_project?: true,
            archived?: true,
            unreviewed?: true
          }
        }
      }

      assert AgentSessionSource.actions(local_session) == [
               {"Open session", :open},
               {"Review changes", :review},
               {"Rename", :rename},
               {"Archive", :archive}
             ]

      # Cross-project sessions omit Review changes since reviewing requires switching projects first.
      assert AgentSessionSource.actions(cross_session) == [
               {"Peek read-only", :peek},
               {"Switch to dfiles", :switch_project},
               {"Rename", :rename},
               {"Restore", :restore}
             ]

      # Background live session Rename resolves the live SessionOrganization origin rather than disk-only fallback.
      bg_pid = spawn_link(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> Process.exit(bg_pid, :kill) end)

      target =
        MingaAgent.Session.ConnectionTarget.new(bg_pid, "bg-live-1", nil, make_ref())

      base = TestHelpers.base_state()

      bg_conv = %MingaEditor.State.Conversation{
        id: "bg-live-1",
        session: bg_pid,
        ui: %MingaEditor.Agent.UIState{
          connection: %{target: target, persistent_drafts?: true}
        }
      }

      state = %{base | conversations: %{"bg-live-1" => bg_conv}}

      bg_item = %Item{
        id: {"bg-live-1", {:live, bg_pid}},
        label: "Background session",
        meta: %{
          session_action: %{
            session_id: "bg-live-1",
            pid: bg_pid,
            title: "Background session",
            project: "minga",
            project_path: "/code/minga",
            cross_project?: false,
            archived?: false,
            unreviewed?: false
          }
        }
      }

      renamed = AgentSessionSource.on_action(:rename, bg_item, state)

      assert {:prompt,
              %{
                prompt_ui: %{
                  handler: MingaEditor.UI.Prompt.AgentSessionRename,
                  context: %{target: ^target}
                }
              }} = renamed.shell_runtime.state.modal

      assert MingaEditor.Agent.SessionOrganization.origin_current?(renamed, %{target: target})
    end
  end

  describe "⌃V and Act Menu :open_split on SymbolSource and JumpListSource" do
    test "SymbolSource focuses the new split at the target symbol while keeping the original pane at its original cursor" do
      content = "line 0\nline 1\ndef target_fn, do: :ok\nline 3\n"
      state = TestHelpers.base_state(content: content)
      orig_win = state.workspace.windows.active
      buf = state.workspace.buffers.active
      origin = MingaEditor.Input.ParserQuery.origin(state, buf)
      {_, focus_source} = origin.focus
      item = %Item{id: {{focus_source, origin.marker}, {2, 4}}, label: "ƒ target_fn"}

      # ⌃V (:picker_open_split)
      opened = open_custom_picker(state, SymbolSource, [item])
      after_ctrl_v = PickerUI.handle_key(opened, ?v, @ctrl)

      assert map_size(after_ctrl_v.workspace.windows.map) == 2
      new_win = after_ctrl_v.workspace.windows.active
      assert new_win != orig_win
      assert after_ctrl_v.workspace.windows.map[orig_win].cursor == {0, 0}
      assert after_ctrl_v.workspace.windows.map[new_win].cursor == {2, 4}
      assert Minga.Buffer.cursor(after_ctrl_v.workspace.buffers.active) == {2, 4}

      # Act Menu :open_split
      state2 = TestHelpers.base_state(content: content)
      orig_win2 = state2.workspace.windows.active
      buf2 = state2.workspace.buffers.active
      origin2 = MingaEditor.Input.ParserQuery.origin(state2, buf2)
      {_, focus_source2} = origin2.focus
      item2 = %Item{id: {{focus_source2, origin2.marker}, {2, 4}}, label: "ƒ target_fn"}

      opened2 = open_custom_picker(state2, SymbolSource, [item2])
      menu_state = PickerUI.handle_key(opened2, ?., @ctrl)
      menu = ActMenuWorkflow.current(menu_state) |> ActMenu.model()
      split_row = Enum.find(menu.rows, &(&1.label == "Open in split"))
      assert split_row != nil

      after_menu = ActMenuWorkflow.click(menu_state, menu.id, split_row.id)
      assert map_size(after_menu.workspace.windows.map) == 2
      new_win2 = after_menu.workspace.windows.active
      assert new_win2 != orig_win2
      assert after_menu.workspace.windows.map[orig_win2].cursor == {0, 0}
      assert after_menu.workspace.windows.map[new_win2].cursor == {2, 4}
      assert Minga.Buffer.cursor(after_menu.workspace.buffers.active) == {2, 4}
    end

    test "JumpListSource focuses the new split at the target entry while keeping the original pane at its original cursor" do
      content = "line 0\nline 1\nline 2\nline 3\n"
      state = TestHelpers.base_state(content: content)
      orig_win = state.workspace.windows.active
      buf = state.workspace.buffers.active
      origin = Source.capture_origin(state)
      item = %Item{id: {origin, {buf, {3, 2}}}, label: "buf:4:3"}

      # ⌃V (:picker_open_split)
      opened = open_custom_picker(state, JumpListSource, [item])
      after_ctrl_v = PickerUI.handle_key(opened, ?v, @ctrl)

      assert map_size(after_ctrl_v.workspace.windows.map) == 2
      new_win = after_ctrl_v.workspace.windows.active
      assert new_win != orig_win
      assert after_ctrl_v.workspace.windows.map[orig_win].cursor == {0, 0}
      assert after_ctrl_v.workspace.windows.map[new_win].cursor == {3, 2}
      assert Minga.Buffer.cursor(after_ctrl_v.workspace.buffers.active) == {3, 2}

      # Act Menu :open_split
      state2 = TestHelpers.base_state(content: content)
      orig_win2 = state2.workspace.windows.active
      buf2 = state2.workspace.buffers.active
      origin2 = Source.capture_origin(state2)
      item2 = %Item{id: {origin2, {buf2, {3, 2}}}, label: "buf:4:3"}

      opened2 = open_custom_picker(state2, JumpListSource, [item2])
      menu_state = PickerUI.handle_key(opened2, ?., @ctrl)
      menu = ActMenuWorkflow.current(menu_state) |> ActMenu.model()
      split_row = Enum.find(menu.rows, &(&1.label == "Open in split"))
      assert split_row != nil

      after_menu = ActMenuWorkflow.click(menu_state, menu.id, split_row.id)
      assert map_size(after_menu.workspace.windows.map) == 2
      new_win2 = after_menu.workspace.windows.active
      assert new_win2 != orig_win2
      assert after_menu.workspace.windows.map[orig_win2].cursor == {0, 0}
      assert after_menu.workspace.windows.map[new_win2].cursor == {3, 2}
      assert Minga.Buffer.cursor(after_menu.workspace.buffers.active) == {3, 2}
    end

    @tag :tmp_dir
    test "ProjectSearchSource and LocationSource Open in split focus the new split on the target file while keeping the original pane unchanged",
         %{tmp_dir: tmp_dir} do
      target_file = Path.join(tmp_dir, "target.ex")
      File.write!(target_file, "line 0\nline 1\ndef found_it, do: :ok\nline 3\n")

      # ProjectSearchSource via Act Menu "Open in split"
      state = TestHelpers.base_state(content: "original content\nsecond line\n")
      orig_win = state.workspace.windows.active
      orig_buf = state.workspace.buffers.active

      search_item = %Item{
        id: %{file: target_file, line: 3, col: 4, text: "def found_it, do: :ok"},
        label: "target.ex:3"
      }

      opened = open_custom_picker(state, ProjectSearchSource, [search_item])
      menu_state = PickerUI.handle_key(opened, ?., @ctrl)
      menu = ActMenuWorkflow.current(menu_state) |> ActMenu.model()
      split_row = Enum.find(menu.rows, &(&1.label == "Open in split"))
      assert split_row != nil

      after_search = ActMenuWorkflow.click(menu_state, menu.id, split_row.id)
      assert map_size(after_search.workspace.windows.map) == 2
      new_win = after_search.workspace.windows.active
      assert new_win != orig_win
      assert {:buffer, ^orig_buf} = after_search.workspace.windows.map[orig_win].content
      assert after_search.workspace.windows.map[orig_win].cursor == {0, 0}

      {:buffer, target_buf} = after_search.workspace.windows.map[new_win].content
      assert target_buf != orig_buf
      assert Minga.Buffer.file_path(target_buf) == target_file
      assert Minga.Buffer.cursor(target_buf) == {2, 4}

      # LocationSource via ⌃V (:picker_open_split)
      state2 = TestHelpers.base_state(content: "original content\nsecond line\n")
      orig_win2 = state2.workspace.windows.active
      orig_buf2 = state2.workspace.buffers.active

      loc_item = %Item{id: {target_file, 2, 4}, label: "target.ex:3:5"}
      opened2 = open_custom_picker(state2, LocationSource, [loc_item])
      after_loc = PickerUI.handle_key(opened2, ?v, @ctrl)

      assert map_size(after_loc.workspace.windows.map) == 2
      new_win2 = after_loc.workspace.windows.active
      assert new_win2 != orig_win2
      assert {:buffer, ^orig_buf2} = after_loc.workspace.windows.map[orig_win2].content
      assert after_loc.workspace.windows.map[orig_win2].cursor == {0, 0}

      {:buffer, target_buf2} = after_loc.workspace.windows.map[new_win2].content
      assert target_buf2 != orig_buf2
      assert Minga.Buffer.file_path(target_buf2) == target_file
      assert Minga.Buffer.cursor(target_buf2) == {2, 4}
    end
  end

  describe "AgentRetainedOutputSource Copy output confirmed-copy flow" do
    test "Act Menu Copy output uses the confirmed-copy flow and keeps the picker open when copy fails" do
      session_pid = spawn_link(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> Process.exit(session_pid, :kill) end)

      target =
        MingaAgent.Session.ConnectionTarget.new(session_pid, "ret-1", nil, make_ref())

      base = TestHelpers.base_state()

      state = %{
        base
        | workspace: %{
            base.workspace
            | agent_ui: %{
                base.workspace.agent_ui
                | connection: %{target: target, persistent_drafts?: true}
              }
          },
          conversations: %{
            "ret-1" => %MingaEditor.State.Conversation{
              id: "ret-1",
              session: session_pid,
              ui: %{base.workspace.agent_ui | connection: %{target: target}}
            }
          },
          last_conversation: "ret-1"
      }

      source_ctx = %{
        origin: {"ret-1", target},
        message_id: 1,
        reference: %{bytes: 12, media_type: "text/plain"},
        selection: {:page, 0}
      }

      item = %Item{
        id: {:copy, {:page, 0}},
        label: "Copy bytes 0–12 (end exclusive)",
        meta: %{source: source_ctx, view: "retained txt", copy: "retained txt"}
      }

      picker_state =
        %PickerState{
          picker: Picker.new([item], title: AgentRetainedOutputSource.title()),
          source: AgentRetainedOutputSource,
          context: source_ctx,
          load_status: :ready
        }
        |> PickerState.begin_query_session()

      opened = ModalWorkflow.open(state, {:picker, PickerPayload.new(picker_state)})
      menu_state = PickerUI.handle_key(opened, ?., @ctrl)
      menu = ActMenuWorkflow.current(menu_state) |> ActMenu.model()
      [%{id: copy_id, label: "Copy output"}] = menu.lead

      # Without an effect scheduler, AgentRetainedOutputCopy.start fails scheduling and keeps the
      # picker open rather than closing it or falsely claiming success.
      after_copy = ActMenuWorkflow.click(menu_state, menu.id, copy_id)

      assert {:picker, %{picker_ui: %{source: AgentRetainedOutputSource}}} =
               after_copy.shell_runtime.state.modal

      refute after_copy.shell_runtime.state.notice.message == "Copied retained output."
    end
  end

  describe "Act Menu stay-open and refresh dispositions" do
    defp open_act_menu_row(state, label) do
      with_menu = PickerUI.handle_key(state, ?., @ctrl)
      menu = ActMenuWorkflow.current(with_menu)
      assert menu != nil
      model = ActMenu.model(menu)
      row = Enum.find(model.lead ++ model.rows, &(&1.label == label))
      assert row != nil, "expected row #{inspect(label)} in #{inspect(model.lead ++ model.rows)}"
      {with_menu, model, row}
    end

    test "AgentSessionSource Archive and Restore keep the Sessions picker open and refresh" do
      dir = Minga.Test.TempDir.create!()
      on_exit(fn -> File.rm_rf!(dir) end)

      :ok =
        MingaAgent.SessionStore.save(
          %{
            id: "archive-me",
            timestamp: "2026-11-01T14:30:00Z",
            title: "Archive me",
            model_name: "test-model",
            messages: [{:user, "Hello"}],
            usage: MingaAgent.TurnUsage.new(),
            continuation: MingaAgent.Session.Continuation.new()
          },
          dir
        )

      opened = AgentSessionSource.open(TestHelpers.base_state(), %{session_store_dir: dir})
      {with_menu, model, archive_row} = open_act_menu_row(opened, "Archive")
      assert archive_row.key == "b"

      after_archive = ActMenuWorkflow.click(with_menu, model.id, archive_row.id)
      assert ActMenuWorkflow.current(after_archive) == nil

      assert {:picker, %{picker_ui: %{source: AgentSessionSource, picker: recent_picker}}} =
               after_archive.shell_runtime.state.modal

      refute Enum.any?(recent_picker.items, fn
               %Item{id: {"archive-me", _}} -> true
               _ -> false
             end)

      assert Enum.any?(recent_picker.items, fn
               %Item{id: {:archive_navigation, %{archive_view: true}}} -> true
               _ -> false
             end)

      # Open the archive view and restore it; the picker stays open and drops it from archived items.
      archived_view =
        after_archive
        |> PickerUI.close()
        |> AgentSessionSource.open(%{session_store_dir: dir, archive_view: true})

      {:picker, %{picker_ui: %{picker: initial_archived}}} =
        archived_view.shell_runtime.state.modal

      archived_idx =
        Enum.find_index(initial_archived.items, fn
          %Item{id: {"archive-me", _}} -> true
          _ -> false
        end)

      assert is_integer(archived_idx)

      archived_moved =
        Enum.reduce(1..archived_idx, archived_view, fn _, acc ->
          PickerUI.handle_key(acc, ?j, @ctrl)
        end)

      {archived_menu, archived_model, restore_row} =
        open_act_menu_row(archived_moved, "Restore")

      assert restore_row.key == "b"

      after_restore = ActMenuWorkflow.click(archived_menu, archived_model.id, restore_row.id)
      assert ActMenuWorkflow.current(after_restore) == nil

      assert {:picker, %{picker_ui: %{source: AgentSessionSource, picker: restored_picker}}} =
               after_restore.shell_runtime.state.modal

      refute Enum.any?(restored_picker.items, fn
               %Item{id: {"archive-me", _}} -> true
               _ -> false
             end)
    end

    test "AgentSessionSource live session Archive stays open and refreshes on receive_result" do
      dir = Minga.Test.TempDir.create!()
      on_exit(fn -> File.rm_rf!(dir) end)

      test_pid = self()

      bg_pid =
        spawn(fn ->
          loop = fn self_fn, archived? ->
            receive do
              {:"$gen_call", from, :metadata} ->
                GenServer.reply(from, %{
                  id: "live-arch-1",
                  title: "Live session",
                  first_prompt: "hi",
                  status: :idle,
                  archived?: archived?,
                  provider_name: "test",
                  model_name: "test-model",
                  turn_count: 1,
                  message_count: 1,
                  cost: 0.0,
                  last_message_at: DateTime.utc_now()
                })

                self_fn.(self_fn, archived?)

              {:"$gen_call", from, {:set_archived, _target, next_archived?}} ->
                GenServer.reply(from, :ok)
                send(test_pid, {:stub_archived, next_archived?})
                self_fn.(self_fn, next_archived?)

              {:"$gen_call", from, _other} ->
                GenServer.reply(from, :ok)
                self_fn.(self_fn, archived?)
            end
          end

          loop.(loop, false)
        end)

      on_exit(fn -> Process.exit(bg_pid, :kill) end)

      target = MingaAgent.Session.ConnectionTarget.new(bg_pid, "live-arch-1", nil, make_ref())

      bg_conv = %MingaEditor.State.Conversation{
        id: "live-arch-1",
        session: bg_pid,
        ui: %MingaEditor.Agent.UIState{
          connection: %{target: target, persistent_drafts?: true}
        }
      }

      bg_item = %Item{
        id: {"live-arch-1", {:live, bg_pid}},
        label: "Live session",
        meta: %{
          session_action: %{
            session_id: "live-arch-1",
            pid: bg_pid,
            title: "Live session",
            project: "minga",
            project_path: "/code/minga",
            cross_project?: false,
            archived?: false,
            unreviewed?: false,
            session_store_dir: dir
          }
        }
      }

      base = %{
        TestHelpers.base_state(rendering: :disabled)
        | conversations: %{"live-arch-1" => bg_conv}
      }

      picker_state =
        %PickerState{
          picker: Picker.new([bg_item], title: AgentSessionSource.title()),
          source: AgentSessionSource,
          context: %{session_store_dir: dir}
        }
        |> PickerState.begin_query_session()

      opened = ModalWorkflow.open(base, {:picker, PickerPayload.new(picker_state)})
      {with_menu, model, archive_row} = open_act_menu_row(opened, "Archive")

      after_archive = ActMenuWorkflow.click(with_menu, model.id, archive_row.id)
      assert ActMenuWorkflow.current(after_archive) == nil

      assert {:picker, %{picker_ui: %{source: AgentSessionSource}}} =
               after_archive.shell_runtime.state.modal

      # When the async metadata write finishes, receive_result refreshes the open Sessions picker.
      :ok =
        MingaAgent.SessionStore.save(
          %{
            id: "disk-after-live",
            timestamp: "2026-11-01T14:30:00Z",
            title: "Disk after live",
            model_name: "test-model",
            messages: [{:user, "Hello"}],
            usage: MingaAgent.TurnUsage.new(),
            continuation: MingaAgent.Session.Continuation.new()
          },
          dir
        )

      assert_receive {:stub_archived, true}

      refreshed =
        MingaEditor.Agent.SessionOrganization.receive_result(
          after_archive,
          %{target: target},
          {:archive, true},
          :ok
        )

      assert {:picker, %{picker_ui: %{source: AgentSessionSource, picker: updated_picker}}} =
               refreshed.shell_runtime.state.modal

      assert Enum.any?(updated_picker.items, fn
               %Item{id: {"live-arch-1", {:live, ^bg_pid}}, label: "[Archived] Live session"} ->
                 true

               _ ->
                 false
             end)

      assert Enum.any?(updated_picker.items, fn
               %Item{id: {"disk-after-live", _}} -> true
               _ -> false
             end)
    end

    test "BufferSource Kill keeps the picker open, updates preview, and closes cleanly when killing the last buffer" do
      {:ok, extra_buf} = Minga.Buffer.start_link(content: "extra buffer")
      base = TestHelpers.base_state(content: "keep buffer")
      keep_buf = base.workspace.buffers.active
      state = MingaEditor.Handlers.BufferRegistry.add_buffer(base, extra_buf)

      opened = PickerUI.open(state, BufferSource)
      {:picker, %{picker_ui: %{picker: initial_picker}}} = opened.shell_runtime.state.modal

      extra_idx =
        Enum.find_index(initial_picker.items, fn
          %Item{id: {:buffer, ^extra_buf}} -> true
          _ -> false
        end)

      assert is_integer(extra_idx)

      moved =
        Enum.reduce(List.duplicate(:down, extra_idx), opened, fn :down, acc ->
          PickerUI.handle_key(acc, ?j, @ctrl)
        end)

      {with_menu, model, kill_row} = open_act_menu_row(moved, "Kill")
      after_kill = ActMenuWorkflow.click(with_menu, model.id, kill_row.id)

      assert ActMenuWorkflow.current(after_kill) == nil

      assert {:picker, %{picker_ui: %{source: BufferSource, picker: refreshed}}} =
               after_kill.shell_runtime.state.modal

      refute Enum.any?(refreshed.items, fn
               %Item{id: {:buffer, ^extra_buf}} -> true
               _ -> false
             end)

      refute Process.alive?(extra_buf)
      assert after_kill.workspace.buffers.active == keep_buf

      # Killing the last open buffer closes the picker cleanly over the launchpad.
      {last_menu, last_model, last_kill_row} = open_act_menu_row(after_kill, "Kill")
      after_last = ActMenuWorkflow.click(last_menu, last_model.id, last_kill_row.id)

      assert ActMenuWorkflow.current(after_last) == nil
      assert after_last.shell_runtime.state.modal == :none
      assert after_last.workspace.buffers.list == []
      refute Process.alive?(keep_buf)
    end

    test "SwitcherSource Close buffer skips refresh when dirty and refreshes when clean" do
      {:ok, dirty_buf} = Minga.Buffer.start_link(content: "dirty switcher buffer")
      :ok = Minga.Buffer.insert_text(dirty_buf, "!")
      {:ok, clean_buf} = Minga.Buffer.start_link(content: "clean switcher buffer")
      base = TestHelpers.base_state(content: "keep switcher buffer")

      state =
        base
        |> MingaEditor.Handlers.BufferRegistry.add_buffer(dirty_buf)
        |> MingaEditor.Handlers.BufferRegistry.add_buffer(clean_buf)

      items = [
        %Item{id: {:buffer, dirty_buf}, label: "dirty"},
        %Item{id: {:buffer, clean_buf}, label: "clean"}
      ]

      picker_state =
        %PickerState{
          picker: Picker.new(items, title: SwitcherSource.title()),
          source: SwitcherSource,
          load_status: :ready
        }
        |> PickerState.begin_query_session()

      opened = ModalWorkflow.open(state, {:picker, PickerPayload.new(picker_state)})
      {dirty_menu, dirty_model, dirty_close} = open_act_menu_row(opened, "Close buffer")
      after_dirty = ActMenuWorkflow.click(dirty_menu, dirty_model.id, dirty_close.id)

      assert ActMenuWorkflow.current(after_dirty) == nil

      assert {:picker, %{picker_ui: %{source: SwitcherSource, load_status: :ready}}} =
               after_dirty.shell_runtime.state.modal

      assert after_dirty.shell_runtime.state.notice.message =~ "unsaved changes"
      assert Process.alive?(dirty_buf)

      # Clean buffer closes and triggers refresh (no effect scheduler in unit test -> :error status).
      moved = PickerUI.handle_key(after_dirty, ?j, @ctrl)
      {clean_menu, clean_model, clean_close} = open_act_menu_row(moved, "Close buffer")
      after_clean = ActMenuWorkflow.click(clean_menu, clean_model.id, clean_close.id)

      assert ActMenuWorkflow.current(after_clean) == nil

      assert {:picker, %{picker_ui: %{source: SwitcherSource, load_status: {:error, _}}}} =
               after_clean.shell_runtime.state.modal

      refute Process.alive?(clean_buf)
    end

    test "RemoteServerSource Upgrade stays open and refreshes row status when upgrade completes" do
      base = TestHelpers.base_state(content: "hello")

      lagging_feedback =
        MingaEditor.State.Feedback.report_remote_version(
          base.feedback,
          "dev-gpu",
          "0.1.0",
          "0.2.0",
          0
        )

      state = %{base | feedback: lagging_feedback}
      sample_item = %Item{id: {:remote, "dev-gpu"}, label: "dev-gpu"}
      assert Source.action_disposition(RemoteServerSource, :upgrade, sample_item) == :stay_open
      assert Source.action_disposition(RemoteServerSource, :start_agent, sample_item) == :close
      assert Source.action_disposition(RemoteServerSource, :messages, sample_item) == :close

      opened =
        PickerUI.open(state, RemoteServerSource, %{
          nodes: [{"dev-gpu", :"dev@lan.local", :connected}]
        })

      {:picker, %{picker_ui: %{picker: initial_picker}}} = opened.shell_runtime.state.modal
      dev_idx = Enum.find_index(initial_picker.items, &(&1.id == {:remote, "dev-gpu"}))
      assert is_integer(dev_idx)

      initial_row = Enum.at(initial_picker.items, dev_idx)
      assert %{tone: :warn, text: "update"} = initial_row.status
      assert initial_row.search_text == "update available"

      moved =
        Enum.reduce(List.duplicate(:down, dev_idx), opened, fn :down, acc ->
          PickerUI.handle_key(acc, ?j, @ctrl)
        end)

      {with_menu, model, upgrade_row} = open_act_menu_row(moved, "Upgrade remote host")
      after_upgrade = ActMenuWorkflow.click(with_menu, model.id, upgrade_row.id)

      assert ActMenuWorkflow.current(after_upgrade) == nil

      assert {:picker, %{picker_ui: %{source: RemoteServerSource}}} =
               after_upgrade.shell_runtime.state.modal

      completed =
        MingaEditor.Remote.HostDrift.apply_upgrade_result(
          after_upgrade,
          "dev-gpu",
          false,
          {:completed, %{version: "0.2.0"}},
          local_version: "0.2.0"
        )

      assert completed.shell_runtime.state.notice.message == "Upgraded dev-gpu to 0.2.0"

      assert {:picker, %{picker_ui: %{source: RemoteServerSource, picker: refreshed}}} =
               completed.shell_runtime.state.modal

      upgraded_row = Enum.find(refreshed.items, &(&1.id == {:remote, "dev-gpu"}))
      assert upgraded_row != nil
      assert upgraded_row.status == nil
      assert upgraded_row.search_text == ""
    end

    test "representative copy actions close only the Act Menu and preserve picker query and items" do
      Mox.stub(Minga.Clipboard.Mock, :write, fn _text -> :ok end)
      base = TestHelpers.base_state(content: "hello")

      cases = [
        {CommandSource, [%Item{id: :save, label: "save"}], "sav", "Copy command name"},
        {ProjectSource, [%Item{id: "/work/example", label: "example"}], "ex", "Copy path"},
        {LocationSource, [%Item{id: {"lib/a.ex", 1, 0}, label: "lib/a.ex:2"}], "lib",
         "Copy file:line"},
        {DirectorySource,
         [
           %Item{
             id: FilesystemCandidate.new(make_ref(), "/work", "/work/a.ex", :file),
             label: "a.ex"
           }
         ], "a.e", "Copy path"},
        {AgentChangesSource, [%Item{id: "lib/a.ex", label: "lib/a.ex"}], "a.e", "Copy path"}
      ]

      for {source, items, query, label} <- cases do
        opened =
          base
          |> open_custom_picker(source, items)
          |> PickerUI.update_picker(fn ps ->
            PickerState.update_picker(ps, Picker.filter(ps.picker, query))
          end)

        {with_menu, model, row} = open_act_menu_row(opened, label)
        after_action = ActMenuWorkflow.click(with_menu, model.id, row.id)

        assert ActMenuWorkflow.current(after_action) == nil, inspect(source)

        assert {:picker, %{picker_ui: %{source: ^source, picker: after_picker}}} =
                 after_action.shell_runtime.state.modal,
               inspect(source)

        assert after_picker.query == query, inspect(source)
        assert after_picker.items == items, inspect(source)
      end
    end

    test "navigating and prompt actions keep :close disposition across all location and item sources" do
      item = %Item{id: :x, label: "x"}

      for {source, action} <- [
            {AgentSessionSource, :open},
            {AgentSessionSource, :open_split},
            {AgentSessionSource, :rename},
            {BufferSource, :switch},
            {BufferSource, :open_split},
            {BufferAllSource, :switch},
            {SwitcherSource, :open},
            {SwitcherSource, :open_split},
            {FileSource, :open},
            {FileSource, :open_split},
            {RecentFileSource, :open},
            {DirectorySource, :open},
            {DirectorySource, :open_split},
            {ProjectSource, :switch},
            {ProjectSource, :remove},
            {AgentChangesSource, :review},
            {AgentChangesSource, :open},
            {CommandSource, :run},
            {LocationSource, :open},
            {LocationSource, :open_split},
            {JumpListSource, :open},
            {ProjectSearchSource, :open},
            {TodoSearchSource, :open},
            {Diagnostics, :open},
            {SymbolSource, :open},
            {WorkspaceSymbolSource, :open}
          ] do
        assert Source.action_disposition(source, action, item) == :close,
               "#{inspect(source)} #{inspect(action)} should close"
      end

      for source <- [
            LocationSource,
            JumpListSource,
            ProjectSearchSource,
            TodoSearchSource,
            Diagnostics,
            SymbolSource,
            WorkspaceSymbolSource
          ] do
        assert Source.action_disposition(source, :copy_location, item) == :stay_open,
               inspect(source)
      end
    end
  end
end
