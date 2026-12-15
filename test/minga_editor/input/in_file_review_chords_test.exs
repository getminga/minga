defmodule MingaEditor.Input.InFileReviewChordsTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  import Bitwise, only: [|||: 2]

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Keymap.Bindings
  alias Minga.Keymap.PromptKeys
  alias Minga.Keymap.Scope
  alias MingaEditor.Agent.UIState
  alias MingaEditor.FocusOwner
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Frontend.TerminalReport
  alias MingaEditor.Input.Router
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.CodeHoverWorkflow
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.Shell.Traditional.ModelineInspection
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.TasksDrawerWorkflow
  alias MingaEditor.State.Frontend, as: FrontendState
  alias Minga.Test.ScopedInputHelpers

  @cmd 0x08
  @ctrl 0x02
  @shift 0x01
  @enter 13
  @backspace 127

  describe "editor scope bindings and formatting" do
    test "binds Cmd and Ctrl review chords on both :normal and :cua while keeping Cmd+." do
      for vim_state <- [:normal, :cua] do
        assert {:command, :keep_minga_change} =
                 Scope.resolve_key(:editor, vim_state, {@enter, @cmd})

        assert {:command, :reject_minga_change} =
                 Scope.resolve_key(:editor, vim_state, {@backspace, @cmd})

        assert {:command, :keep_minga_change} =
                 Scope.resolve_key(:editor, vim_state, {@enter, @ctrl})

        assert {:command, :reject_minga_change} =
                 Scope.resolve_key(:editor, vim_state, {@backspace, @ctrl})

        assert {:command, :agent_abort} =
                 Scope.resolve_key(:editor, vim_state, {?., @cmd})
      end
    end

    test "preserves existing Bindings.format_key contracts and formats chords cleanly" do
      assert Bindings.format_key({13, 0}) == "RET"
      assert Bindings.format_key({?s, 0x02}) == "C-s"
      assert Bindings.format_key({13, @cmd}) == "D-RET"
      assert Bindings.format_key({127, @cmd}) == "D-DEL"
      assert Bindings.format_key({13, @ctrl}) == "C-RET"
      assert Bindings.format_key({127, @ctrl}) == "C-DEL"

      assert PromptKeys.format_chord({13, @cmd}) == "⌘↩"
      assert PromptKeys.format_chord({127, @cmd}) == "⌘⌫"
      assert PromptKeys.format_chord({13, @ctrl}) == "⌃↩"
      assert PromptKeys.format_chord({127, @ctrl}) == "⌃⌫"
    end
  end

  describe "in-file review chords across editing modes" do
    for {label, key} <- [{"Cmd", {@enter, @cmd}}, {"Ctrl", {@enter, @ctrl}}] do
      @tag key: key
      test "#{label}+Return keeps in Vim normal mode without corrupting text", %{key: {cp, mods}} do
        {ctx, buf} = editor_with_minga_edit("alpha\nbeta\ngamma", 1, 0, "BETA", 4)
        send_key_sync(ctx, cp, mods)

        assert editor_mode(ctx) == :normal
        assert buffer_content(ctx) == "alpha\nBETA\ngamma"
        assert :empty = Buffer.prepare_review(buf, {:cursor, 1})
      end
    end

    for {label, key} <- [{"Cmd", {@backspace, @cmd}}, {"Ctrl", {@backspace, @ctrl}}] do
      @tag key: key
      test "#{label}+Backspace rejects in Vim normal mode and restores original text", %{
        key: {cp, mods}
      } do
        {ctx, buf} = editor_with_minga_edit("alpha\nbeta\ngamma", 1, 0, "BETA", 4)
        send_key_sync(ctx, cp, mods)

        assert editor_mode(ctx) == :normal
        assert buffer_content(ctx) == "alpha\nbeta\ngamma"
        assert :empty = Buffer.prepare_review(buf, {:cursor, 1})
      end
    end

    test "Cmd+Return keeps and Cmd+Backspace rejects in Vim insert mode without inserting newline or deleting" do
      {ctx, buf} = editor_with_minga_edit("alpha\nbeta\ngamma", 1, 0, "BETA", 4)
      send_keys_sync(ctx, "i")
      assert editor_mode(ctx) == :insert

      send_key_sync(ctx, @enter, @cmd)
      assert editor_mode(ctx) == :insert
      assert buffer_content(ctx) == "alpha\nBETA\ngamma"
      assert :empty = Buffer.prepare_review(buf, {:cursor, 1})

      {ctx2, buf2} = editor_with_minga_edit("alpha\nbeta\ngamma", 1, 0, "BETA", 4)
      send_keys_sync(ctx2, "i")
      send_key_sync(ctx2, @backspace, @cmd)
      assert editor_mode(ctx2) == :insert
      assert buffer_content(ctx2) == "alpha\nbeta\ngamma"
      assert :empty = Buffer.prepare_review(buf2, {:cursor, 1})
    end

    test "Ctrl+Return and Ctrl+Backspace work in Vim insert mode while plain Return and Backspace still edit text" do
      {ctx, buf} = editor_with_minga_edit("alpha\nbeta\ngamma", 1, 0, "BETA", 4)
      send_keys_sync(ctx, "i")
      send_key_sync(ctx, @enter, @ctrl)
      assert editor_mode(ctx) == :insert
      assert buffer_content(ctx) == "alpha\nBETA\ngamma"
      assert :empty = Buffer.prepare_review(buf, {:cursor, 1})

      send_key_sync(ctx, @enter, 0)
      assert buffer_content(ctx) == "alpha\n\nBETA\ngamma"

      send_key_sync(ctx, @backspace, 0)
      assert buffer_content(ctx) == "alpha\nBETA\ngamma"
    end

    test "Cmd and Ctrl chords keep and reject in Vim visual mode and exit back to normal" do
      {ctx, buf} = editor_with_minga_edit("alpha\nbeta\ngamma", 1, 0, "BETA", 4)
      send_keys_sync(ctx, "vll")
      assert editor_mode(ctx) == :visual

      send_key_sync(ctx, @enter, @cmd)
      assert editor_mode(ctx) == :normal
      assert buffer_content(ctx) == "alpha\nBETA\ngamma"
      assert :empty = Buffer.prepare_review(buf, {:cursor, 1})

      {ctx2, buf2} = editor_with_minga_edit("alpha\nbeta\ngamma", 1, 0, "BETA", 4)
      send_keys_sync(ctx2, "vll")
      send_key_sync(ctx2, @backspace, @ctrl)
      assert editor_mode(ctx2) == :normal
      assert buffer_content(ctx2) == "alpha\nbeta\ngamma"
      assert :empty = Buffer.prepare_review(buf2, {:cursor, 1})
    end

    test "Cmd and Ctrl chords keep and reject in CUA mode at cursor and over a selection" do
      {ctx, buf} =
        editor_with_minga_edit("alpha\nbeta\ngamma", 1, 0, "BETA", 4, editing_model: :cua)

      send_key_sync(ctx, @enter, @cmd)
      assert buffer_content(ctx) == "alpha\nBETA\ngamma"
      assert :empty = Buffer.prepare_review(buf, {:cursor, 1})

      {ctx2, buf2} =
        editor_with_minga_edit("alpha\nbeta\ngamma", 1, 0, "BETA", 4, editing_model: :cua)

      send_key_sync(ctx2, ?a, @cmd)
      assert editor_mode(ctx2) == :visual
      send_key_sync(ctx2, @backspace, @cmd)
      assert buffer_content(ctx2) == "alpha\nbeta\ngamma"
      assert :empty = Buffer.prepare_review(buf2, {:cursor, 1})
    end

    test "SPC a y and SPC a d leader fallbacks remain functional" do
      {ctx, buf} = editor_with_minga_edit("alpha\nbeta\ngamma", 1, 0, "BETA", 4)
      send_keys_sync(ctx, "<SPC>ay")
      assert buffer_content(ctx) == "alpha\nBETA\ngamma"
      assert :empty = Buffer.prepare_review(buf, {:cursor, 1})

      {ctx2, buf2} = editor_with_minga_edit("alpha\nbeta\ngamma", 1, 0, "BETA", 4)
      send_keys_sync(ctx2, "<SPC>ad")
      assert buffer_content(ctx2) == "alpha\nbeta\ngamma"
      assert :empty = Buffer.prepare_review(buf2, {:cursor, 1})
    end

    test "away from a pending Minga change, chords do not corrupt buffer text across modes" do
      for editing_model <- [:vim, :cua] do
        ctx = start_editor("plain line\nsecond line", editing_model: editing_model)
        buf = active_buffer(ctx)
        :ok = Buffer.move_to(buf, {0, 3})

        if editing_model == :vim do
          send_keys_sync(ctx, "i")
        end

        for key <- [{@enter, @cmd}, {@backspace, @cmd}, {@enter, @ctrl}, {@backspace, @ctrl}] do
          {cp, mods} = key
          send_key_sync(ctx, cp, mods)
          assert buffer_content(ctx) == "plain line\nsecond line"
        end
      end

      ctx = start_editor("plain line\nsecond line")
      :ok = Buffer.move_to(active_buffer(ctx), {0, 3})
      send_keys_sync(ctx, "vll")
      send_key_sync(ctx, @enter, @cmd)
      assert buffer_content(ctx) == "plain line\nsecond line"
    end

    test "unbound Ctrl+Shift+Return passes through and pending prompts still own the next key" do
      {ctx, buf} = editor_with_minga_edit("alpha\nbeta\ngamma", 1, 0, "BETA", 4)
      send_key_sync(ctx, @enter, @ctrl ||| @shift)
      assert {:ok, _, {:minga, "task-1"}, 1} = Buffer.prepare_review(buf, {:cursor, 1})

      send_keys_sync(ctx, ":")
      assert editor_mode(ctx) == :command
      send_key_sync(ctx, @enter, @cmd)
      assert {:ok, _, {:minga, "task-1"}, 1} = Buffer.prepare_review(buf, {:cursor, 1})
    end

    test "CUA search and command modes keep Ctrl+C interrupt working while ignoring review chords" do
      {ctx, buf} =
        editor_with_minga_edit("alpha\nbeta\ngamma", 1, 0, "BETA", 4,
          editing_model: :cua,
          rendering: :enabled
        )

      send_gui_action(ctx, {:execute_command, "which_key_open"})
      send_gui_action(ctx, {:which_key_press, "SPC", ?s, 0})
      send_gui_action(ctx, {:which_key_press, "SPC s", ?s, 0})
      assert editor_mode(ctx) == :search

      send_key_sync(ctx, @enter, @cmd)
      send_key_sync(ctx, @enter, @ctrl)
      assert editor_mode(ctx) == :search
      assert {:ok, _, {:minga, "task-1"}, 1} = Buffer.prepare_review(buf, {:cursor, 1})

      send_keys_sync(ctx, "al")
      send_key_sync(ctx, @backspace, @cmd)
      assert minibuffer(ctx) == "/a"
      assert buffer_content(ctx) == "alpha\nBETA\ngamma"
      assert {:ok, _, {:minga, "task-1"}, 1} = Buffer.prepare_review(buf, :latest)

      send_key_sync(ctx, ?c, @ctrl)
      assert editor_mode(ctx) == :normal
      assert buffer_content(ctx) == "alpha\nBETA\ngamma"
      assert {:ok, _, {:minga, "task-1"}, 1} = Buffer.prepare_review(buf, {:cursor, 1})

      send_gui_action(ctx, {:execute_command, "which_key_open"})
      send_gui_action(ctx, {:which_key_press, "SPC", ?s, 0})
      send_gui_action(ctx, {:which_key_press, "SPC s", ?r, 0})
      assert editor_mode(ctx) == :command
      send_key_sync(ctx, @enter, @cmd)
      send_key_sync(ctx, @enter, @ctrl)
      send_key_sync(ctx, @backspace, @cmd)
      assert editor_mode(ctx) == :command
      assert minibuffer(ctx) == ":%s"
      assert {:ok, _, {:minga, "task-1"}, 1} = Buffer.prepare_review(buf, {:cursor, 1})
    end

    test "Vim Normal pending find cancels on Cmd+Return and numeric count is disarmed when review chord runs" do
      {ctx, buf} = editor_with_minga_edit("alpha\nbeta\ngamma\ndelta", 1, 0, "BETA", 4)

      send_keys_sync(ctx, "f")
      assert editor_state(ctx).workspace.editing.mode_state.pending == {:find, :f}
      assert Minga.Editing.owns_next_key?(editor_state(ctx))

      send_key_sync(ctx, @enter, @cmd)
      assert editor_state(ctx).workspace.editing.mode_state.pending == nil
      refute Minga.Editing.owns_next_key?(editor_state(ctx))
      assert {:ok, _, {:minga, "task-1"}, 1} = Buffer.prepare_review(buf, {:cursor, 1})

      send_keys_sync(ctx, "2")
      assert editor_state(ctx).workspace.editing.mode_state.count == 2

      send_key_sync(ctx, @enter, @cmd)
      assert :empty = Buffer.prepare_review(buf, {:cursor, 1})
      assert editor_state(ctx).workspace.editing.mode_state.count == nil

      send_keys_sync(ctx, "j")
      assert buffer_cursor(ctx) == {2, 0}
    end
  end

  describe "focus isolation with agent split, composer, and drawers" do
    test "Cmd+Return reaches a focused code buffer beside an open agent split" do
      {state, _session, file_buffer} = ScopedInputHelpers.activated_agent_state()

      :ok =
        Buffer.apply_edit(file_buffer, 0, 5, 0, 11, "MINGA", EditSource.minga("task-1", "step"))

      :ok = Buffer.move_to(file_buffer, {0, 6})

      state = %{state | workspace: SessionState.focus_window(state.workspace, 1, nil)}
      assert FocusOwner.buffer_edit_target(state) == :document

      next_state = Router.route_key(state, @enter, @cmd)
      assert :empty = Buffer.prepare_review(file_buffer, {:cursor, 1})
      assert NoticeWorkflow.message(next_state) =~ "Kept"
    end

    test "Cmd+Return does not act on background buffer when composer or tasks drawer owns focus" do
      {state, _session, file_buffer} = ScopedInputHelpers.activated_agent_state()

      :ok =
        Buffer.apply_edit(file_buffer, 0, 5, 0, 11, "MINGA", EditSource.minga("task-1", "step"))

      :ok = Buffer.move_to(file_buffer, {0, 6})

      agent_focused = ScopedInputHelpers.focus_prompt(state, "hello")
      assert agent_focused.workspace.keymap_scope == :agent
      _ = Router.route_key(agent_focused, @enter, @cmd)
      assert {:ok, _, {:minga, "task-1"}, 1} = Buffer.prepare_review(file_buffer, {:cursor, 1})

      panel_focused =
        %{state | workspace: SessionState.set_keymap_scope(state.workspace, :editor)}
        |> Map.put(:last_conversation, nil)
        |> then(fn s ->
          %UIState.Panel{} = panel = s.workspace.agent_ui.panel

          ui =
            UIState.replace_panel(s.workspace.agent_ui, %UIState.Panel{
              panel
              | visible: true,
                input_focused: true
            })

          %{s | workspace: SessionState.set_agent_ui(s.workspace, ui)}
        end)

      _ = Router.route_key(panel_focused, @enter, @cmd)
      assert {:ok, _, {:minga, "task-1"}, 1} = Buffer.prepare_review(file_buffer, {:cursor, 1})

      drawer_open =
        state
        |> then(&%{&1 | workspace: SessionState.focus_window(&1.workspace, 1, nil)})
        |> TasksDrawerWorkflow.open()

      assert FocusOwner.buffer_edit_target(drawer_open) == :none
      refute FocusOwner.admits_buffer_edit_command?(drawer_open, :keep_minga_change)
      _ = Router.route_key(drawer_open, @enter, @cmd)
      assert {:ok, _, {:minga, "task-1"}, 1} = Buffer.prepare_review(file_buffer, {:cursor, 1})
    end
  end

  describe "shortcut hint resolution across frontends and surfaces" do
    test "resolves Cmd chords on macOS GUI, Ctrl chords on GTK and Kitty terminals, and leader fallback otherwise" do
      ctx =
        start_editor("alpha\nbeta\ngamma",
          backend: :gui,
          capabilities: %Capabilities{frontend_type: :native_gui, platform: :macos}
        )

      buf = active_buffer(ctx)
      :ok = Buffer.apply_edit(buf, 1, 0, 1, 4, "BETA", EditSource.minga("task-1", "step"))
      :ok = Buffer.move_to(buf, {1, 0})

      mac_state = editor_state(ctx)
      assert InFileReview.source_key(mac_state, :keep_minga_change) == "⌘↩"
      assert InFileReview.source_key(mac_state, :reject_minga_change) == "⌘⌫"

      cua_mac = %{
        mac_state
        | interaction: MingaEditor.State.Interaction.new(editing_model: :cua)
      }

      assert InFileReview.source_key(cua_mac, :keep_minga_change) == "⌘↩"
      assert InFileReview.source_key(cua_mac, :reject_minga_change) == "⌘⌫"

      visual_mac = put_visual_mode(mac_state)
      assert InFileReview.source_key(visual_mac, :keep_minga_change) == "⌘↩"
      assert InFileReview.source_key(visual_mac, :reject_minga_change) == "⌘⌫"

      %FrontendState{} = mac_frontend = mac_state.frontend

      gtk_state = %{
        mac_state
        | frontend: %FrontendState{
            mac_frontend
            | backend: :gtk,
              capabilities: %Capabilities{frontend_type: :native_gui, platform: :gtk4}
          }
      }

      assert InFileReview.source_key(gtk_state, :keep_minga_change) == "⌃↩"
      assert InFileReview.source_key(gtk_state, :reject_minga_change) == "⌃⌫"

      kitty_report = %TerminalReport{features: %{kitty_keyboard: {:detected, :answered}}}

      kitty_tui = %{
        mac_state
        | frontend:
            FrontendState.accept_terminal_report(
              %FrontendState{
                mac_frontend
                | backend: :tui,
                  capabilities: %Capabilities{frontend_type: :tui, platform: :tui}
              },
              kitty_report
            )
      }

      assert InFileReview.source_key(kitty_tui, :keep_minga_change) == "⌃↩"
      assert InFileReview.source_key(kitty_tui, :reject_minga_change) == "⌃⌫"

      plain_tui = %{
        mac_state
        | frontend: %FrontendState{
            mac_frontend
            | backend: :tui,
              capabilities: %Capabilities{frontend_type: :tui, platform: :tui},
              terminal_report: nil
          }
      }

      assert InFileReview.source_key(plain_tui, :keep_minga_change) == "SPC a y"
      assert InFileReview.source_key(plain_tui, :reject_minga_change) == "SPC a d"
    end

    test "populates Act menu, attribution hover, and Modeline inspection with Cmd chords on macOS GUI" do
      {ctx, _buf} =
        editor_with_minga_edit("alpha\nbeta\ngamma", 1, 0, "BETA", 4,
          backend: :gui,
          capabilities: %Capabilities{frontend_type: :native_gui, platform: :macos}
        )

      send_keys_sync(ctx, "g.")
      menu = Runtime.state(editor_state(ctx).shell_runtime).act_menu

      assert [
               {%{key: "y", label: "Keep change", hint: "⌘↩"}, {:review, :keep}},
               {%{key: "n", label: "Reject change", hint: "⌘⌫"}, {:review, :reject}}
             ] = menu.lead

      send_keys_sync(ctx, "<Esc>")
      state = editor_state(ctx)
      hovered = CodeHoverWorkflow.open_cursor(state)
      popup = Runtime.state(hovered.shell_runtime).hover_popup
      text = hover_plain_text(popup.content_lines)
      assert text =~ "⌘↩ keep · ⌘⌫ reject"

      inspected = ModelineInspection.open(state)
      inspect_popup = Runtime.state(inspected.shell_runtime).hover_popup
      inspect_text = hover_plain_text(inspect_popup.content_lines)
      assert inspect_text =~ "⌘↩"
      assert inspect_text =~ "⌘⌫"
    end
  end

  defp editor_with_minga_edit(content, line, col, replacement, len, opts \\ []) do
    ctx = start_editor(content, opts)
    buf = active_buffer(ctx)

    assert {:ok, _receipt} =
             BufferProcess.replace_byte_range_if_version(
               buf,
               Buffer.version(buf),
               {line, col},
               len,
               replacement,
               EditSource.minga("task-1", "step")
             )

    :ok = Buffer.move_to(buf, {line, col})
    {ctx, buf}
  end

  defp put_visual_mode(state) do
    visual = %Minga.Mode.VisualState{visual_type: :char, visual_anchor: {1, 0}}
    %{state | workspace: SessionState.transition_mode(state.workspace, :visual, visual)}
  end

  defp hover_plain_text(lines) do
    Enum.map_join(lines, "\n", fn {runs, _kind} ->
      Enum.map_join(runs, "", fn {text, _style} -> text end)
    end)
  end
end
