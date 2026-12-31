defmodule MingaEditor.Handlers.GuiActionHandler.AdmissionTest do
  use Minga.Test.EditorCase, async: true

  alias Minga.Buffer
  alias MingaEditor.FocusOwner
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Handlers.GuiActionHandler.Admission
  alias MingaEditor.Shell.Traditional.ActMenu
  alias MingaEditor.Shell.Traditional.ExtensionsDrawerWorkflow
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State.Frontend
  alias MingaEditor.State.ModalOverlay.Picker, as: PickerPayload
  alias MingaEditor.State.Onboarding
  alias MingaEditor.State.Picker, as: PickerState
  alias MingaEditor.UI.Picker

  test "exclusive_modal precedence puts onboarding above act_menu and ignores non-exclusive completion" do
    ctx = start_editor("hello")
    state = editor_state(ctx)
    assert FocusOwner.exclusive_modal(state) == :none

    menu = ActMenu.new("File", :neutral, nil, {:prompt, 1}, [], [])

    with_menu = %{
      state
      | shell_runtime:
          MingaEditor.Shell.Runtime.install_traditional_state(
            state.shell_runtime,
            ShellState.put_act_menu(state.shell_runtime.state, menu)
          )
    }

    assert FocusOwner.exclusive_modal(with_menu) == :act_menu

    onboarding =
      Onboarding.new(
        origin: :setup,
        config_path: Path.join(System.tmp_dir!(), "nonexistent/config.exs"),
        gui_settings_path: Path.join(System.tmp_dir!(), "nonexistent/gui_settings.exs"),
        rollback_snapshot: %{
          editing_model: :vim,
          theme: :catppuccin_frappe,
          font_family: "Menlo",
          font_size: 13,
          font_ligatures: true,
          font_size_override: nil
        }
      )

    with_onboarding =
      ModalWorkflow.transition(with_menu, {:onboarding, onboarding})

    assert FocusOwner.exclusive_modal(with_onboarding) == :onboarding
  end

  test "admission gate rejects surface commands like extension_list while a picker is open" do
    ctx = start_editor("hello")
    state = editor_state(ctx)

    picker = Picker.new([%Picker.Item{id: :a, label: "Alpha"}], title: "Agents")
    ps = %PickerState{picker: picker, source: MingaEditor.UI.Picker.CommandSource}
    picker_open = ModalWorkflow.open(state, {:picker, PickerPayload.new(ps)})

    assert FocusOwner.exclusive_modal(picker_open) == :picker
    refute Admission.admits?(picker_open, {:execute_command, "extension_list"})
    refute Admission.admits?(picker_open, {:notification_action, 1, "retry"})
    assert Admission.admits?(picker_open, {:picker_query_changed, 1, 1, "a"})
    assert Admission.admits?(picker_open, {:picker_item_activate, 1, 1})
    assert Admission.admits?(picker_open, {:act_menu_target, {:picker, 1, 1}})
    assert Admission.admits?(picker_open, {:execute_command, "which_key_open"})
    assert Admission.admits?(picker_open, {:config_update, "theme", "catppuccin_frappe"})
    assert Admission.admits?(picker_open, {:picker_fit, 1, 10})
    assert Admission.admits?(picker_open, {:focus_window, 2, 1})
    assert Admission.admits?(picker_open, {:scroll_to_line, 1, 1, 10})
    assert Admission.admits?(picker_open, {:scroll_to_visual_rank, 1, 1, 10})
    assert Admission.admits?(picker_open, {:execute_command, "half_page_down"})
    assert Admission.admits?(picker_open, {:execute_command, "quit_all"})

    menu = ActMenu.new("Task", :neutral, nil, {:prompt, 1}, [], [])

    with_menu = %{
      state
      | shell_runtime:
          MingaEditor.Shell.Runtime.install_traditional_state(
            state.shell_runtime,
            ShellState.put_act_menu(state.shell_runtime.state, menu)
          )
    }

    assert Admission.admits?(with_menu, {:execute_command, "quit_all"})
    assert Admission.admits?(with_menu, {:tasks_drawer_action, {:click, 1, "y"}, {1, true}})
    refute Admission.admits?(with_menu, {:execute_command, "extension_list"})
  end

  @tag :tmp_dir
  test "GuiActionHandler.dispatch admits Finder open_file and open_file_dialog while blocking modeline extension_list behind a picker",
       %{tmp_dir: dir} do
    path = Path.join(dir, "from_finder.txt")
    File.write!(path, "opened from finder")

    ctx = start_editor("original")
    parent = self()
    {:ok, port_manager} = Task.start_link(fn -> lifecycle_port_loop(parent) end)

    state =
      editor_state(ctx)
      |> Map.update!(:frontend, fn %Frontend{} = frontend ->
        %Frontend{
          frontend
          | capabilities: %Capabilities{frontend_type: :native_gui, semantic_ui: true},
            port_manager: port_manager
        }
      end)

    picker = Picker.new([%Picker.Item{id: :a, label: "Alpha"}], title: "Agents")
    ps = %PickerState{picker: picker, source: MingaEditor.UI.Picker.CommandSource}
    picker_open = ModalWorkflow.open(state, {:picker, PickerPayload.new(ps)})

    assert Admission.admits?(picker_open, {:open_file, path})
    assert Admission.admits?(picker_open, {:execute_command, "open_file_dialog"})

    blocked = GuiActionHandler.dispatch(picker_open, {:execute_command, "extension_list"})
    assert blocked == picker_open
    assert ExtensionsDrawerWorkflow.shown(blocked) == nil

    refute Admission.admits?(picker_open, {:surface_action, 8, 1, "filter_updates", 0})

    refute Admission.admits?(
             picker_open,
             {:surface_action_payload, 8, 1, "set_query", 0, 0, "go"}
           )

    refute Admission.admits?(picker_open, {:surface_action, 8, 1, "connect_all", 0})
    refute Admission.admits?(picker_open, {:surface_action, 8, 1, "filter_detected", 0})

    _dialog_state =
      GuiActionHandler.dispatch(picker_open, {:execute_command, "open_file_dialog"})

    assert_receive {:file_dialog_command, command}
    assert {_request_id, :open, ""} = decode_file_dialog_request(command)

    opened = GuiActionHandler.dispatch(picker_open, {:open_file, path})
    assert Buffer.file_path(opened.workspace.buffers.active) == path
    assert Buffer.content(opened.workspace.buffers.active) == "opened from finder"
  end

  test "open_file remains blocked under new_project and conflict modals" do
    ctx = start_editor("original")
    state = editor_state(ctx)

    conflict =
      ModalWorkflow.transition(
        state,
        {:conflict, MingaEditor.State.ModalOverlay.Conflict.new(ctx.buffer, "conflict")}
      )

    assert FocusOwner.exclusive_modal(conflict) == :conflict
    refute Admission.admits?(conflict, {:open_file, "/tmp/demo.ex"})
    refute Admission.admits?(conflict, {:execute_command, "open_file_dialog"})
    refute Admission.admits?(conflict, {:scroll_to_line, 1, 1, 10})
    refute Admission.admits?(conflict, {:scroll_to_visual_rank, 1, 1, 10})

    new_project =
      ModalWorkflow.transition(
        state,
        {:new_project, %MingaEditor.State.ModalOverlay.NewProject{}}
      )

    assert FocusOwner.exclusive_modal(new_project) == :new_project
    refute Admission.admits?(new_project, {:open_file, "/tmp/demo.ex"})
    refute Admission.admits?(new_project, {:execute_command, "open_file_dialog"})
    refute Admission.admits?(new_project, {:scroll_to_line, 1, 1, 10})
    refute Admission.admits?(new_project, {:scroll_to_visual_rank, 1, 1, 10})
    assert Admission.admits?(new_project, {:surface_action, 193, 1, "submit", 0})
    assert Admission.admits?(new_project, {:surface_action, 193, 1, "cancel", 0})

    assert Admission.admits?(
             new_project,
             {:surface_action_payload, 193, 1, "change", 0, 0, "/tmp/p"}
           )

    onboarding =
      Onboarding.new(
        origin: :setup,
        config_path: Path.join(System.tmp_dir!(), "nonexistent/config.exs"),
        gui_settings_path: Path.join(System.tmp_dir!(), "nonexistent/gui_settings.exs"),
        rollback_snapshot: %{
          editing_model: :vim,
          theme: :catppuccin_frappe,
          font_family: "Menlo",
          font_size: 13,
          font_ligatures: true,
          font_size_override: nil
        }
      )

    with_onboarding = ModalWorkflow.transition(state, {:onboarding, onboarding})
    assert FocusOwner.exclusive_modal(with_onboarding) == :onboarding
    assert Admission.admits?(with_onboarding, {:surface_action, 194, 1, "next", 0})

    assert Admission.admits?(
             with_onboarding,
             {:surface_action_payload, 194, 1, "set_theme", 0, 0, "catppuccin_frappe"}
           )

    assert Admission.admits?(
             with_onboarding,
             {:surface_action_payload, 194, 1, "set_font_family", 0, 42, "JetBrains Mono"}
           )

    assert Admission.admits?(with_onboarding, :onboarding_oauth_start)

    assert Admission.admits?(
             with_onboarding,
             {:surface_action_payload, 194, 1, "set_ai_plugin_selected", 1, 0, "claude"}
           )

    assert Admission.admits?(with_onboarding, {:surface_action, 194, 1, "open_home", 0})

    picker = Picker.new([%Picker.Item{id: :a, label: "Alpha"}], title: "Agents")
    ps = %PickerState{picker: picker, source: MingaEditor.UI.Picker.CommandSource}
    picker_open = ModalWorkflow.open(state, {:picker, PickerPayload.new(ps)})
    refute Admission.admits?(picker_open, {:surface_action, 193, 1, "submit", 0})
    refute Admission.admits?(picker_open, {:surface_action, 194, 1, "next", 0})
    refute Admission.admits?(picker_open, :onboarding_oauth_start)

    refute Admission.admits?(
             picker_open,
             {:surface_action_payload, 194, 1, "set_ai_plugin_selected", 1, 0, "claude"}
           )

    refute Admission.admits?(picker_open, {:surface_action, 194, 1, "open_home", 0})
  end

  test "quit_all dismisses an open Act Menu and hides it from FrameIntent while quit_prompt is active" do
    ctx = start_editor("hello")
    send_keys_sync(ctx, "i!")
    assert Buffer.dirty?(ctx.buffer)

    state = editor_state(ctx)
    menu = ActMenu.new("File", :neutral, nil, {:prompt, 1}, [], [])

    with_menu = %{
      state
      | shell_runtime:
          MingaEditor.Shell.Runtime.install_traditional_state(
            state.shell_runtime,
            ShellState.put_act_menu(state.shell_runtime.state, menu)
          )
    }

    assert FocusOwner.exclusive_modal(with_menu) == :act_menu
    assert Admission.admits?(with_menu, {:execute_command, "quit_all"})

    prompted = GuiActionHandler.dispatch(with_menu, {:execute_command, "quit_all"})
    assert prompted.session.pending_quit != nil
    assert prompted.shell_runtime.state.act_menu == nil
    assert FocusOwner.exclusive_modal(prompted) == :quit_prompt
    assert MingaEditor.RenderPipeline.FrameIntent.from_editor_state(prompted).act_menu == :hidden

    # Even if an Act Menu remained attached while a quit prompt is pending, FrameIntent hides it.
    with_both = %{
      prompted
      | shell_runtime:
          MingaEditor.Shell.Runtime.install_traditional_state(
            prompted.shell_runtime,
            ShellState.put_act_menu(prompted.shell_runtime.state, menu)
          )
    }

    assert MingaEditor.RenderPipeline.FrameIntent.from_editor_state(with_both).act_menu == :hidden

    canceled = MingaEditor.Commands.execute(prompted, :quit_prompt_cancel)
    assert canceled.session.pending_quit == nil
  end

  defp lifecycle_port_loop(parent) do
    receive do
      {:"$gen_call", from, {:send_lifecycle_command, command}} ->
        send(parent, {:file_dialog_command, command})
        GenServer.reply(from, :accepted)
        lifecycle_port_loop(parent)
    end
  end

  defp decode_file_dialog_request(
         <<_opcode, payload_length::16, payload::binary-size(payload_length)>>
       ) do
    <<request_id::32, kind::8, path_length::16, path::binary-size(path_length)>> = payload
    {request_id, if(kind == 0, do: :open, else: :other), path}
  end
end
