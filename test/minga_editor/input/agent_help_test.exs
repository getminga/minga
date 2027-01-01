defmodule MingaEditor.Input.AgentHelpTest do
  use ExUnit.Case, async: true

  alias MingaEditor.Agent.UIState
  alias MingaEditor.Commands.Agent, as: AgentCommands
  alias MingaEditor.FocusTree
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Input.AgentHelp
  alias MingaEditor.Input.Router
  alias MingaEditor.Layout
  alias MingaEditor.Layout.SurfaceRegistry
  alias MingaEditor.PickerUI
  alias MingaEditor.RenderModel.UI.AgentHelpBuilder
  alias MingaEditor.RenderPipeline.Input, as: RenderInput
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.Workflow
  alias MingaEditor.State.Render
  alias MingaEditor.State.Windows
  alias MingaEditor.UI.Picker.CommandSource
  alias MingaEditor.Window

  @draft "Keep this draft while reading Help."

  test "Escape and question mark close Help without changing the covered editing context" do
    for mode <- [:insert, :normal], key <- [27, ??] do
      {state, prompt} = help_state(mode)
      updated = Router.route_key(state, key, 0)

      refute MingaEditor.Input.AgentHelp.active?(updated)
      assert updated.workspace.agent_ui.panel.input_focused
      assert updated.workspace.editing == state.workspace.editing
      assert updated.workspace.windows == state.workspace.windows
      assert Minga.Buffer.content(prompt) == @draft
    end
  end

  test "covered typing, submission and paste cannot edit or submit the draft" do
    {state, prompt} = help_state(:insert)

    for key <- [?x, 13] do
      updated = Router.route_key(state, key, 0)
      assert updated.workspace.agent_ui == state.workspace.agent_ui
      assert updated.workspace.editing == state.workspace.editing
    end

    updated = Router.route_paste(state, "Unrelated pasted text")
    assert updated.workspace.agent_ui == state.workspace.agent_ui
    assert Minga.Buffer.content(prompt) == @draft

    hidden = AgentCommands.scope_dismiss_help(state)
    assert {:passthrough, ^hidden} = AgentHelp.handle_key(hidden, ?x, 0)
    assert {:passthrough, ^hidden} = AgentHelp.handle_paste(hidden, "text")
  end

  test "named Help controls preserve the covered conversation and draft" do
    {state, prompt} = help_state(:insert)

    ui = UIState.dismiss_help(state.workspace.agent_ui)

    state = Workflow.install_agent_ui(state, ui)
    opened = GuiActionHandler.dispatch(state, {:execute_command, "agent_toggle_help"})

    assert %{visible?: true, groups: [_ | _]} =
             AgentHelpBuilder.build(Context.from_editor_state(opened))

    assert opened.workspace.windows == state.workspace.windows

    closed = GuiActionHandler.dispatch(opened, {:execute_command, "agent_dismiss_help"})
    assert closed.workspace.agent_ui == state.workspace.agent_ui
    assert AgentCommands.scope_dismiss_help(closed) == closed
    assert Minga.Buffer.content(prompt) == @draft
  end

  test "Agent Help on Linux GTK4 CUA shows Alt+. (⌥.) for Stop and never emits ⌘." do
    {state, _prompt} = help_state(:normal, Capabilities.for_backend(:gtk))
    cua_state = %{state | interaction: %{state.interaction | editing_model: :cua}}

    help = AgentHelpBuilder.build(Context.from_editor_state(cua_state))
    assert help.visible?

    all_bindings = Enum.flat_map(help.groups, fn {_title, bindings} -> bindings end)

    assert Enum.any?(all_bindings, fn {keys, desc} ->
             keys == "Alt+. (⌥.)" and String.starts_with?(desc, "Stop")
           end)

    refute Enum.any?(all_bindings, fn {keys, _desc} ->
             String.contains?(keys, "⌘") or String.contains?(keys, "Cmd+")
           end)

    refute Enum.any?(all_bindings, fn {keys, desc} ->
             String.contains?(keys, "Ctrl-c") and String.contains?(desc, "stop")
           end)

    refute Enum.any?(all_bindings, fn {keys, desc} ->
             keys == "a" and String.contains?(desc, "session")
           end)

    assert {"a / t / l", "Choose a trust or rule grant shown on the active card"} in all_bindings
  end

  test "Linux GTK4 CUA opens Agent Help with ? from the transcript while keeping ? as text in the composer" do
    options = start_supervised!({Minga.Config.Options, name: nil})

    {state, prompt} =
      help_state(:normal, Capabilities.for_backend(:gtk),
        help_visible: false,
        input_focused: false,
        options_server: options
      )

    cua_transcript = %{
      state
      | interaction:
          MingaEditor.State.Interaction.new(editing_model: :cua, options_server: options),
        workspace: SessionState.set_keymap_scope(state.workspace, :agent)
    }

    refute AgentHelp.active?(cua_transcript)

    opened = Router.route_key(cua_transcript, ??, 0)
    assert AgentHelp.active?(opened)

    help = AgentHelpBuilder.build(Context.from_editor_state(opened))
    assert help.visible?

    all_bindings = Enum.flat_map(help.groups, fn {_title, bindings} -> bindings end)
    assert {"?", "This help overlay"} in all_bindings
    assert {"Alt+. (⌥.)", "Stop; the queue is kept"} in all_bindings

    closed = Router.route_key(opened, ??, 0)
    refute AgentHelp.active?(closed)
    assert Minga.Buffer.content(prompt) == @draft

    for panel_visible <- [false, true] do
      Minga.Buffer.replace_content(prompt, @draft)
      Minga.Buffer.move_to(prompt, {0, String.length(@draft)})

      focused_ui = %{
        cua_transcript.workspace.agent_ui
        | panel: %{
            cua_transcript.workspace.agent_ui.panel
            | visible: panel_visible,
              input_focused: true
          }
      }

      cua_composer = Workflow.install_agent_ui(cua_transcript, focused_ui)
      after_question = Router.route_key(cua_composer, ??, 0)

      refute AgentHelp.active?(after_question)
      assert Minga.Buffer.content(prompt) == @draft <> "?"
    end
  end

  test "Help placement covers only the active fitted pane and yields to the picker" do
    {state, _prompt} = help_state(:normal)
    id = state.workspace.windows.active
    rect = {2, 4, 72, 18}

    layout = %Layout{
      terminal: {0, 0, 80, 24},
      editor_area: {1, 0, 80, 21},
      window_layouts: %{id => %{total: {1, 0, 80, 21}, content: rect}},
      status_bar: {22, 0, 80, 1},
      minibuffer: {23, 0, 80, 1}
    }

    state = %{state | render: Render.stage_layout(state.render, layout)}

    for source <- [state, RenderInput.from_editor_state(state)] do
      tree = FocusTree.from_state(source)
      assert %{content_type: :agent_help} = FocusTree.hit_test(tree, 2, 4)
      refute FocusTree.hit_test(tree, 22, 4).content_type == :agent_help
      assert SurfaceRegistry.rect_for_in(SurfaceRegistry.from_tree(tree), :agent_help) == rect
    end

    picker = PickerUI.open(state, CommandSource)
    refute Enum.any?(SurfaceRegistry.placements(picker), &(&1.surface_id == :agent_help))
  end

  test "Help uses the editor area when a terminal split cannot show readable instructions" do
    area = {1, 0, 40, 11}

    for rect <- [{1, 10, 9, 11}, {1, 10, 3, 11}, {1, 10, 20, 1}] do
      {state, prompt} = help_state(:normal, %Capabilities{frontend_type: :tui, semantic_ui: true})
      id = state.workspace.windows.active

      layout = %Layout{
        terminal: {0, 0, 40, 14},
        editor_area: area,
        window_layouts: %{id => %{total: rect, content: rect}},
        status_bar: {12, 0, 40, 1},
        minibuffer: {13, 0, 40, 1}
      }

      state = %{state | render: Render.stage_layout(state.render, layout)}

      for source <- [state, RenderInput.from_editor_state(state)] do
        tree = FocusTree.from_state(source)
        assert SurfaceRegistry.rect_for_in(SurfaceRegistry.from_tree(tree), :agent_help) == area
        assert %{content_type: :agent_help} = FocusTree.hit_test(tree, 1, 0)
      end

      closed = GuiActionHandler.dispatch(state, {:execute_command, "agent_dismiss_help"})
      assert closed.workspace.windows == state.workspace.windows
      assert Minga.Buffer.content(prompt) == @draft
    end
  end

  defp help_state(mode, capabilities \\ %Capabilities{}, opts \\ []) do
    options_opts =
      case Keyword.fetch(opts, :options_server) do
        {:ok, server} -> [options_server: server]
        :error -> []
      end

    prompt =
      start_supervised!({Minga.Buffer, [content: @draft] ++ options_opts},
        id: {:help_prompt, make_ref()}
      )

    ui = %UIState{
      panel: %UIState.Panel{
        input_focused: Keyword.get(opts, :input_focused, true),
        prompt_buffer: prompt,
        help_visible: Keyword.get(opts, :help_visible, true)
      }
    }

    state =
      TestHelpers.base_state([backend: :gui, capabilities: capabilities] ++ options_opts)
      |> Workflow.install_agent_ui(ui)

    id = state.workspace.windows.active

    windows =
      Windows.replace_window(
        state.workspace.windows,
        id,
        Window.new_agent_chat(id, "fixture-agent", MingaEditor.Viewport.new(24, 80), nil)
      )

    workspace =
      state.workspace
      |> SessionState.set_windows(windows)
      |> SessionState.transition_mode(mode)

    {%{state | workspace: workspace}, prompt}
  end
end
