defmodule MingaEditor.RenderPipeline.ChromeDirtyTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Protocol.{Encode, Opcodes}
  alias Minga.RenderModel.UI.StructuredList
  alias Minga.Test.Call
  alias Minga.Test.RecordingFrontend
  alias MingaEditor.Extension.{PanelOffers, Sidebar}
  alias MingaEditor.Extension.Sidebar.View
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Input.Sidebar, as: SidebarInput
  alias MingaEditor.RenderPipeline.Input
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Test.FakeShell

  @op_begin_frame Opcodes.begin_frame()
  @op_structured_list Opcodes.gui_structured_list()
  @extension_sidebar Encode.encode_structured_list_surface(:extension_sidebar)
  @sidebar_placement Encode.encode_structured_list_placement(:sidebar)

  setup do
    table = Module.concat(__MODULE__, "Sidebar#{System.unique_integer([:positive])}")
    start_supervised!({Sidebar, name: table, notify: false})

    frontend =
      start_supervised!(
        {RecordingFrontend, owner: self()},
        id: {:chrome_dirty_frontend, System.unique_integer([:positive])}
      )

    Process.put(:chrome_dirty_frontend, frontend)
    %{sidebar_registry: table}
  end

  defp base_state(opts \\ []) do
    TestHelpers.base_state(Keyword.put(opts, :port_manager, Process.get(:chrome_dirty_frontend)))
  end

  describe "chrome_fingerprint/1" do
    test "same input produces same fingerprint" do
      state = base_state()
      input = Input.from_editor_state(state)

      fp1 = Input.chrome_fingerprint(input)
      fp2 = Input.chrome_fingerprint(input)

      assert fp1 == fp2
    end

    test "changing vim mode changes fingerprint" do
      state = base_state()
      input = Input.from_editor_state(state)
      fp_normal = Input.chrome_fingerprint(input)

      # Simulate mode change
      ws = input.workspace
      editing = %{ws.editing | mode: :insert}
      input2 = %{input | workspace: %{ws | editing: editing}}
      fp_insert = Input.chrome_fingerprint(input2)

      assert fp_normal != fp_insert
    end

    test "changing theme changes fingerprint" do
      state = base_state()
      input = Input.from_editor_state(state)
      fp_before = Input.chrome_fingerprint(input)

      input2 =
        put_frame(input, %{
          input.intent.frame
          | theme: MingaEditor.UI.Theme.get!(:catppuccin_latte)
        })

      fp_after = Input.chrome_fingerprint(input2)

      assert fp_before != fp_after
    end

    test "saving a dirty buffer changes fingerprint without changing buffer version" do
      dir =
        Path.join(System.tmp_dir!(), "minga-chrome-save-#{System.unique_integer([:positive])}")

      File.mkdir_p!(dir)
      path = Path.join(dir, "saved.ex")
      File.write!(path, "defmodule Saved do\nend\n")

      state = base_state(content: File.read!(path))
      buf = state.workspace.buffers.active
      :ok = BufferProcess.save_as(buf, path)
      :ok = BufferProcess.insert_text(buf, "# dirty\n")
      version_before = BufferProcess.version(buf)
      fp_dirty = state |> Input.from_editor_state() |> Input.chrome_fingerprint()

      :ok = BufferProcess.save(buf)
      version_after = BufferProcess.version(buf)
      fp_clean = state |> Input.from_editor_state() |> Input.chrome_fingerprint()

      assert version_after == version_before
      assert fp_dirty != fp_clean
    end

    test "moving cursor changes fingerprint" do
      state = base_state()
      buf = state.workspace.buffers.active

      input1 = Input.from_editor_state(state)
      fp1 = Input.chrome_fingerprint(input1)

      # Move cursor in the buffer
      Minga.Buffer.move_to(buf, {1, 0})

      input2 = Input.from_editor_state(state)
      fp2 = Input.chrome_fingerprint(input2)

      assert fp1 != fp2
    end

    test "changing file tree changes fingerprint" do
      state = base_state()
      input = Input.from_editor_state(state)
      fp1 = Input.chrome_fingerprint(input)

      # Simulate file tree focus change
      ws = input.workspace
      ft = %{ws.file_tree | visibility: :focused}
      input2 = %{input | workspace: %{ws | file_tree: ft}}
      fp2 = Input.chrome_fingerprint(input2)

      assert fp1 != fp2
    end

    test "shell-owned chrome state changes fingerprint through shell hook" do
      state = base_state()
      input = Input.from_editor_state(state)
      fp1 = Input.chrome_fingerprint(input)

      state = MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "Updated")

      input2 = Input.from_editor_state(state)
      fp2 = Input.chrome_fingerprint(input2)

      assert fp1 != fp2
    end

    test "scroll-backed chrome fingerprint uses each render snapshot's sequence after edit and undo" do
      state = base_state()
      buffer = state.workspace.buffers.active
      before = BufferProcess.render_snapshot(buffer, 0, 1)
      :ok = BufferProcess.insert_text(buffer, "new ")
      :ok = BufferProcess.undo(buffer)
      restored = BufferProcess.render_snapshot(buffer, 0, 1)
      assert before.version == restored.version
      assert before.change_sequence < restored.change_sequence

      input = Input.from_editor_state(state)
      active = input.windows.active
      scroll = %{cursor_line: 0, cursor_byte_col: 0}

      assert Input.chrome_fingerprint(input, %{active => Map.put(scroll, :snapshot, before)}) !=
               Input.chrome_fingerprint(input, %{active => Map.put(scroll, :snapshot, restored)})
    end

    test "generic fingerprint treats non-Traditional shell state as opaque" do
      frame = %{
        Input.from_editor_state(base_state()).intent.frame
        | shell: FakeShell,
          shell_state: {:opaque, :shell_state}
      }

      input = base_state() |> Input.from_editor_state() |> put_frame(frame)

      assert is_integer(Input.chrome_fingerprint(input))
    end

    test "unchanged input between frames produces stable fingerprint" do
      state = base_state()
      input = Input.from_editor_state(state)

      # Simulate two frames with no state changes
      fp_frame1 = Input.chrome_fingerprint(input)
      fp_frame2 = Input.chrome_fingerprint(input)

      assert fp_frame1 == fp_frame2
    end
  end

  describe "chrome skip integration" do
    test "cached chrome does not hide sidebar row, layout, or input changes", %{
      sidebar_registry: table
    } do
      source = :config
      test_pid = self()

      assert :ok =
               Sidebar.register(table, source, %{
                 id: "outline",
                 display_name: "Outline",
                 visible?: true,
                 preferred_width: 25,
                 semantic_kind: "outline",
                 snapshot: [rows: [%{id: "a", text: "initial-outline-row"}]],
                 action_handler: fn state, action, context ->
                   send(test_pid, {action, context})
                   state
                 end
               })

      frontend = Process.get(:chrome_dirty_frontend)
      {:ok, host} = Minga.Extension.Publication.host(table)
      state = TestHelpers.gui_state(panel_publication: host, port_manager: frontend)
      {state, commands} = render_sidebar_commands(state)
      assert {offer, 0, rows} = outline_command(commands)
      assert offer > 0
      assert rows =~ "initial-outline-row"
      # The native sidebar is outside the reported editor grid; its placement
      # travels in the list command, not in a BEAM cell rectangle.
      editor_area = state.render.layout.editor_area
      original_fingerprint = chrome_fingerprint(state)

      assert :ok =
               Sidebar.publish_snapshot(table, source, "outline",
                 rows: [%{id: "b", text: "updated-outline-row"}]
               )

      {state, commands} = render_sidebar_commands(state)
      assert {changed_offer, 0, rows} = outline_command(commands)
      assert changed_offer != offer
      assert rows =~ "updated-outline-row"
      refute rows =~ "initial-outline-row"
      assert chrome_fingerprint(state) == original_fingerprint

      _ =
        GuiActionHandler.dispatch(state, {:surface_action, @extension_sidebar, offer, "visit", 1})

      refute_received {"visit", _}

      assert :ok = Sidebar.set_visible(table, source, "outline", false)
      {state, commands} = render_sidebar_commands(state)
      assert {0, 0, _} = outline_command(commands)
      assert state.render.layout.editor_area == editor_area

      _ =
        GuiActionHandler.dispatch(
          state,
          {:surface_action, @extension_sidebar, changed_offer, "visit", 1}
        )

      refute_received {"visit", _}
      assert {:passthrough, _} = SidebarInput.handle_key(state, 13, 0)
      assert chrome_fingerprint(state) == original_fingerprint

      assert :ok = Sidebar.focus(table, source, "outline")
      {state, commands} = render_sidebar_commands(state)
      assert {offer, 1, rows} = outline_command(commands)
      assert offer > 0
      assert rows =~ "updated-outline-row"
      assert state.render.layout.editor_area == editor_area

      _ =
        GuiActionHandler.dispatch(state, {:surface_action, @extension_sidebar, offer, "visit", 1})

      assert_receive {"visit", %{item_id: "b"}}
      assert {:handled, _} = SidebarInput.handle_key(state, 13, 0)
      assert_receive {"key", %{codepoint: 13, sidebar_id: "outline"}}
      assert MingaEditor.FocusOwner.derive(state).surface == :sessions_sidebar
    end

    test "second render with unchanged state skips chrome rebuild" do
      state = base_state()

      # First render: builds chrome fresh in renderer-owned state.
      state1 = TestHelpers.run_pipeline(state)
      cache1 = Call.state(state1.render.renderer).caches
      fp_after_first = cache1.chrome_prev_fingerprint
      chrome_after_first = cache1.chrome_prev_result

      assert fp_after_first != nil, "fingerprint should be cached after first render"
      assert chrome_after_first != nil, "chrome result should be cached after first render"

      # Second render: must thread state1 so caches survive between frames.
      state2 = TestHelpers.run_pipeline(state1)
      cache2 = Call.state(state2.render.renderer).caches
      fp_after_second = cache2.chrome_prev_fingerprint
      chrome_after_second = cache2.chrome_prev_result

      assert fp_after_second == fp_after_first,
             "fingerprint should be stable across unchanged frames"

      assert chrome_after_second === chrome_after_first
    end

    test "render after cursor move rebuilds chrome" do
      state = base_state()
      buf = state.workspace.buffers.active

      # First render.
      state1 = TestHelpers.run_pipeline(state)
      fp_before = Call.state(state1.render.renderer).caches.chrome_prev_fingerprint

      # Move cursor (changes status bar data).
      Minga.Buffer.move_to(buf, {1, 0})

      # Second render with caches from first frame so fingerprint comparison works.
      state2 = TestHelpers.run_pipeline(state1)
      fp_after = Call.state(state2.render.renderer).caches.chrome_prev_fingerprint

      assert fp_before != fp_after, "cursor move should change chrome fingerprint"
    end

    test "render after active buffer changes rebuilds status bar data" do
      dir =
        Path.join(System.tmp_dir!(), "minga-chrome-dirty-#{System.unique_integer([:positive])}")

      File.mkdir_p!(dir)
      first_path = Path.join(dir, "first.ex")
      second_path = Path.join(dir, "second.ex")
      File.write!(first_path, "defmodule First do\nend\n")
      File.write!(second_path, "defmodule Second do\nend\n")

      state = base_state(content: File.read!(first_path))
      first_buf = state.workspace.buffers.active
      :ok = BufferProcess.save_as(first_buf, first_path)
      {:ok, second_buf} = BufferProcess.start_link(content: File.read!(second_path))
      :ok = BufferProcess.save_as(second_buf, second_path)

      state1 = TestHelpers.run_pipeline(state)
      fp_before = Call.state(state1.render.renderer).caches.chrome_prev_fingerprint

      switched = %{
        state1
        | workspace:
            SessionState.set_buffers(state1.workspace, %{
              state1.workspace.buffers
              | active: second_buf,
                list: [first_buf, second_buf],
                active_index: 1
            })
      }

      switched = %{
        switched
        | workspace: SessionState.activate_buffer(switched.workspace, switched.workspace.buffers)
      }

      state2 = TestHelpers.run_pipeline(switched)
      renderer_cache = Call.state(state2.render.renderer).caches
      fp_after = renderer_cache.chrome_prev_fingerprint

      assert %MingaEditor.StatusBar.Data{
               common: %MingaEditor.StatusBar.Data.Common{status: status},
               content: %MingaEditor.StatusBar.Data.Buffer{}
             } = renderer_cache.chrome_prev_result.status_bar_data

      assert fp_before != fp_after
      assert status.file.name == "second.ex"
    end
  end

  defp render_sidebar_commands(state) do
    state = View.capture(state)
    {_entry, target} = View.frame(state)
    {rendered, commands} = render_commands(state)
    {PanelOffers.frame_applied(rendered, PanelOffers.frame_binding(state, target)), commands}
  end

  defp render_commands(state) do
    frontend = Process.get(:chrome_dirty_frontend)
    updated = TestHelpers.run_pipeline(state)
    assert_receive {:frontend_commands, ^frontend, [<<@op_begin_frame, _::binary>> | _] = cmds}
    {updated, cmds}
  end

  defp outline_command(commands) do
    id = StructuredList.extension_sidebar_instance_id("outline")

    Enum.find_value(commands, fn
      <<@op_structured_list, _length::32, @extension_sidebar, ^id::64, @sidebar_placement,
        offer::64, focused, rows::binary>> ->
        {offer, focused, rows}

      _ ->
        nil
    end)
  end

  defp chrome_fingerprint(state),
    do: Call.state(state.render.renderer).caches.chrome_prev_fingerprint

  defp put_frame(input, frame) do
    %{input | intent: %{input.intent | frame: frame}}
  end
end
