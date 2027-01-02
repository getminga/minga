defmodule MingaEditor.Input.ScopedAgentSubStatesTest do
  use ExUnit.Case, async: true

  @moduledoc false
  @moduletag :tmp_dir

  import Minga.Test.ScopedInputHelpers

  alias MingaAgent.ToolApproval.Preview, as: ApprovalPreview
  alias MingaAgent.ToolApproval.Public
  alias MingaAgent.ToolApproval.Target
  alias MingaEditor.Agent.PendingApproval
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.State.Agent, as: AgentState

  test "the Stop row hint follows the focused composer's key route, not the running turn" do
    state = base_state(keymap_scope: :agent, agentic_active: true)
    ui = PromptBuffer.set_input_focused(state.workspace.agent_ui, true)
    state = MingaEditor.Shell.Traditional.Workflow.install_agent_ui(state, ui)

    macos_state = %{
      state
      | frontend: %{
          state.frontend
          | capabilities: MingaEditor.Frontend.Capabilities.for_backend(:gui)
        }
    }

    gtk_state = %{
      state
      | frontend: %{
          state.frontend
          | capabilities: MingaEditor.Frontend.Capabilities.for_backend(:gtk)
        }
    }

    owner = %Minga.RenderModel.UI.FocusOwner{
      surface: :agent,
      responder: :editor_view,
      window_id: 1
    }

    for mode <- [:insert, :normal] do
      workspace = MingaEditor.Session.State.transition_mode(state.workspace, mode)

      assert MingaEditor.Input.Scoped.agent_stop_key_hint(
               %{macos_state | workspace: workspace},
               owner
             ) == "⌘."

      assert MingaEditor.Input.Scoped.agent_stop_key_hint(
               %{gtk_state | workspace: workspace},
               owner
             ) == nil
    end

    for key <- [?v, ?d] do
      {:handled, pending} = walk_surface_handlers(macos_state, key, 0)
      assert MingaEditor.Input.Scoped.agent_stop_key_hint(pending, owner) == nil
    end

    assert MingaEditor.Input.Scoped.agent_stop_key_hint(macos_state, %{owner | surface: :picker}) ==
             nil
  end

  test "Linux GTK4 CUA surfaces advertise ⌥. stop hint and dispatch Alt+. to stop regardless of space_leader" do
    options = start_supervised!({Minga.Config.Options, name: nil})

    for space_leader <- [:off, :chord] do
      {:ok, ^space_leader} = Minga.Config.Options.set(options, :space_leader, space_leader)

      state = base_state(keymap_scope: :agent, agentic_active: true)

      gtk_cua_state = %{
        state
        | interaction:
            MingaEditor.State.Interaction.new(editing_model: :cua, options_server: options),
          frontend: %{
            state.frontend
            | capabilities: MingaEditor.Frontend.Capabilities.for_backend(:gtk)
          }
      }

      agent_owner = %Minga.RenderModel.UI.FocusOwner{
        surface: :agent,
        responder: :editor_view,
        window_id: 1
      }

      for focused <- [true, false] do
        ui = PromptBuffer.set_input_focused(gtk_cua_state.workspace.agent_ui, focused)
        current = MingaEditor.Shell.Traditional.Workflow.install_agent_ui(gtk_cua_state, ui)

        assert MingaEditor.Input.Scoped.agent_stop_key_hint(current, agent_owner) == "⌥."

        assert MingaEditor.Input.Scoped.command_route(current, {?., 0x04}) ==
                 {:command, :agent_abort}

        assert MingaEditor.Input.Scoped.command_route(current, {?c, 0x02}) ==
                 {:command, :agent_copy_code_block}

        expected_help_route = if focused, do: :not_found, else: {:command, :agent_toggle_help}
        assert MingaEditor.Input.Scoped.command_route(current, {??, 0}) == expected_help_route
      end

      editor_state = %{
        gtk_cua_state
        | workspace: MingaEditor.Session.State.set_keymap_scope(gtk_cua_state.workspace, :editor)
      }

      editor_owner = %Minga.RenderModel.UI.FocusOwner{
        surface: :editor,
        responder: :editor_view,
        window_id: 1
      }

      assert MingaEditor.Input.Scoped.agent_stop_key_hint(editor_state, editor_owner) == "⌥."

      assert MingaEditor.Input.Scoped.command_route(editor_state, {?., 0x04}) ==
               {:command, :agent_abort}
    end
  end

  test "Alt+. passes through open @-mention completion in CUA to reach Scoped" do
    options = start_supervised!({Minga.Config.Options, name: nil})
    state = base_state(keymap_scope: :agent, agentic_active: true, input_focused: true)

    completion =
      MingaEditor.Agent.MentionCompletion.new(
        ["lib/test.ex"],
        %MingaEditor.Agent.MentionRanking.Signals{open: ["lib/test.ex"]},
        0,
        0
      )

    state =
      state
      |> MingaEditor.Shell.Traditional.Workflow.install_agent_panel(%{
        state.workspace.agent_ui.panel
        | mention_completion: completion
      })
      |> Map.put(
        :interaction,
        MingaEditor.State.Interaction.new(editing_model: :cua, options_server: options)
      )

    assert {:passthrough, after_completion} =
             MingaEditor.Input.MentionCompletion.handle_key(state, ?., 0x04)

    assert after_completion.workspace.agent_ui.panel.mention_completion == nil

    assert MingaEditor.Input.Scoped.command_route(after_completion, {?., 0x04}) ==
             {:command, :agent_abort}
  end

  describe "agent scope — tool approval sub-state" do
    setup do
      state = base_state(keymap_scope: :agent, agentic_active: true)

      approval =
        PendingApproval.new(
          self(),
          Public.new(
            Target.new("scoped-fixture", "admitted-request", "tc_123"),
            "write_file",
            %{"path" => "/tmp/test.txt"},
            ApprovalPreview.new(:args, "", [])
          )
        )

      state =
        MingaEditor.Shell.Traditional.Workflow.install_agent_state(
          state,
          AgentState.set_pending_approval(
            MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state),
            approval
          )
        )

      {:ok, state: state}
    end

    test "Esc defers the approval: the request stays pending", %{state: state} do
      assert {:passthrough, ^state} = MingaEditor.Input.ToolApproval.handle_key(state, 27, 0)
    end

    test "unrelated key passes through approval routing", %{state: state} do
      {:handled, new_state} = walk_surface_handlers(state, ?x, 0)
      # The approval handler passes it through, and downstream routing still handles the key.
      assert MingaEditor.Shell.Traditional.State.agent(new_state.shell_runtime.state).pending_approval !=
               nil
    end

    test "approval keys typed into an open command line stay in the command line", %{
      state: state
    } do
      state =
        Enum.reduce([?:, ?q, ?a, ?y, ?t, ?n], state, fn cp, acc ->
          {:handled, acc} = walk_surface_handlers(acc, cp, 0)
          acc
        end)

      assert state.workspace.editing.mode == :command
      assert state.workspace.editing.mode_state.input == "qaytn"

      assert MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state).pending_approval !=
               nil
    end

    test "approval keys after SPC h k are described instead of approving", %{state: state} do
      for key <- [?y, ?a, ?t, ?n, 13] do
        described = walk_keys(state, [{?\s, 0}, {?h, 0}, {?k, 0}, {key, 0}])

        refute Minga.Editing.key_sequence_pending?(described)
        assert help_text(described) =~ "Key"

        assert MingaEditor.Shell.Traditional.State.agent(described.shell_runtime.state).pending_approval !=
                 nil
      end
    end

    test "only triggers when input is not focused", %{state: state} do
      # If input is focused in insert mode, approval keys should not be intercepted
      state =
        MingaEditor.Shell.Traditional.Workflow.install_agent_panel(
          state,
          (fn p ->
             %{p | input_focused: true, visible: true}
           end).(state.workspace.agent_ui.panel)
        )

      state = %{
        state
        | workspace: %{state.workspace | editing: %{state.workspace.editing | mode: :insert}}
      }

      {:handled, new_state} = walk_surface_handlers(state, ?y, 0)
      # Should have typed 'y' into input, not approved
      assert MingaEditor.Agent.PromptBuffer.input_text(new_state.workspace.agent_ui.panel) =~ "y"
    end

    # The card's hint (`Minga.Keymap.Scope.Agent.approval_key_hint/1`) promises these keys reach its own,
    # including the leading esc an open @-mention popup takes first, in both editing models.
    test "the card's hint leaves the composer, with an esc for an open completion popup", %{
      state: state
    } do
      options = start_supervised!({Minga.Config.Options, name: nil})

      popup =
        MingaEditor.Agent.MentionCompletion.new(
          ["lib/test.ex"],
          %MingaEditor.Agent.MentionRanking.Signals{open: ["lib/test.ex"]},
          0,
          0
        )

      for {model, mode, popup, focus} <- [
            {:vim, :insert, nil, :insert},
            {:vim, :normal, nil, :normal},
            {:vim, :insert, popup, :insert},
            {:vim, :normal, popup, :normal},
            {:cua, nil, nil, :cua},
            {:cua, nil, popup, :cua}
          ] do
        focused =
          state
          |> MingaEditor.Shell.Traditional.Workflow.install_agent_panel(%{
            state.workspace.agent_ui.panel
            | input_focused: true,
              visible: true,
              mention_completion: popup
          })
          # The CUA composer keeps the editor's own mode; only Vim rows set one.
          |> then(fn s ->
            if mode,
              do: %{s | workspace: %{s.workspace | editing: %{s.workspace.editing | mode: mode}}},
              else: s
          end)
          |> then(fn s ->
            if model == :cua,
              do: %{
                s
                | interaction:
                    MingaEditor.State.Interaction.new(
                      editing_model: :cua,
                      options_server: options
                    )
              },
              else: s
          end)

        {escs, _action} =
          Minga.Keymap.Scope.Agent.approval_key_hint(focus, if(popup, do: 1, else: 0))

        presses = for "esc" <- String.split(escs), do: {27, 0}
        {last, before} = List.pop_at(presses, -1)
        label = "#{model} #{mode} popup=#{popup != nil}"

        still_focused = walk_keys(focused, before)
        assert still_focused.workspace.agent_ui.panel.input_focused, label
        assert {:passthrough, _} = MingaEditor.Input.ToolApproval.handle_key(still_focused, ?y, 0)

        left = walk_keys(still_focused, [last])
        refute left.workspace.agent_ui.panel.input_focused, label
        assert {:handled, _answered} = MingaEditor.Input.ToolApproval.handle_key(left, ?y, 0)
      end
    end

    test "from `:` in the composer, the hint's esc esc cancels the command line and then leaves the composer",
         %{state: state} do
      focused =
        MingaEditor.Shell.Traditional.Workflow.install_agent_panel(
          state,
          %{state.workspace.agent_ui.panel | input_focused: true, visible: true}
        )

      command = walk_keys(focused, [{?:, 0}])
      assert command.workspace.editing.mode == :command
      assert {"esc esc", _action} = Minga.Keymap.Scope.Agent.approval_key_hint(:other_mode)

      once = walk_keys(command, [{27, 0}])
      assert once.workspace.agent_ui.panel.input_focused

      left = walk_keys(once, [{27, 0}])
      refute left.workspace.agent_ui.panel.input_focused
      assert left.workspace.keymap_scope == :agent
      assert {:handled, _answered} = MingaEditor.Input.ToolApproval.handle_key(left, ?y, 0)
    end
  end

  test "reopening the conversation resumes the retained draft before the next character" do
    state =
      base_state(keymap_scope: :agent, agentic_active: true, input_focused: true)
      |> MingaEditor.Commands.Agent.scope_focus_input()
      |> MingaEditor.Commands.Agent.input_paste("Retained draft")

    state =
      state
      |> MingaEditor.Agent.ConversationWorkflow.focus_source()
      |> MingaEditor.Commands.Agent.toggle_agent_split()
      |> MingaEditor.Commands.Agent.scope_focus_input()

    assert {:handled, state} = walk_surface_handlers(state, ?z, 0)

    assert MingaEditor.Agent.PromptBuffer.input_text(state.workspace.agent_ui.panel) ==
             "Retained draftz"
  end

  test "prompt arrows preserve text and route the next shifted character to the prompt" do
    routes = [
      {MingaEditor.Input.Scoped, false},
      {MingaEditor.Input.AgentPanel, true},
      {:stack, false},
      {:stack, true}
    ]

    for {route, visible} <- routes, left <- [57_350, 0xF702], modifiers <- [0, 1] do
      state =
        base_state(
          keymap_scope: :agent,
          agentic_active: true,
          input_focused: true,
          panel_visible: visible
        )
        |> MingaEditor.Commands.Agent.scope_focus_input()
        |> MingaEditor.Commands.Agent.input_paste("abcd")

      [real_buffer] = state.workspace.buffers.list
      real_before = {Minga.Buffer.content(real_buffer), Minga.Buffer.cursor(real_buffer)}
      prompt = state.workspace.agent_ui.panel.prompt_buffer

      handlers =
        case route do
          :stack -> MingaEditor.Input.surface_handlers(state)
          module -> [module]
        end

      dispatch = fn state, cp, mods ->
        Enum.reduce_while(handlers, {:passthrough, state}, fn handler, {_, current} ->
          case handler.handle_key(current, cp, mods) do
            {:handled, updated} -> {:halt, {:handled, updated}}
            {:passthrough, updated} -> {:cont, {:passthrough, updated}}
          end
        end)
      end

      assert {:handled, state} = dispatch.(state, left, modifiers)
      assert {:handled, state} = dispatch.(state, left, modifiers)
      assert Minga.Buffer.content(prompt) == "abcd"
      assert Minga.Buffer.cursor(prompt) == {0, 2}
      assert Minga.Editing.mode(state) == :insert
      refute Minga.Editing.selecting?(state)

      assert {:handled, state} = dispatch.(state, ?X, 1)
      assert Minga.Buffer.content(prompt) == "abXcd"
      refute state.workspace.buffers.active
      assert {Minga.Buffer.content(real_buffer), Minga.Buffer.cursor(real_buffer)} == real_before
    end
  end

  test "CUA save leaves the unfocused source untouched and quit still sees it as dirty" do
    events = Module.concat(__MODULE__, "ShortcutEvents#{System.unique_integer([:positive])}")
    start_supervised!({Registry, keys: :duplicate, name: events}, id: events)
    options = start_supervised!({Minga.Config.Options, name: nil, events_registry: events})
    {:ok, true} = Minga.Config.Options.set(options, :confirm_quit, true)

    for key <- [?s, ?q] do
      state =
        base_state(keymap_scope: :agent, agentic_active: true, input_focused: true)
        |> MingaEditor.Commands.Agent.scope_focus_input()
        |> MingaEditor.Commands.Agent.input_paste("Retained draft")

      state = %{
        state
        | interaction:
            MingaEditor.State.Interaction.new(editing_model: :cua, options_server: options)
      }

      [real_buffer] = state.workspace.buffers.list
      Minga.Buffer.insert_text(real_buffer, "changed")

      result =
        Enum.reduce_while(
          MingaEditor.Input.surface_handlers(state),
          {:passthrough, state},
          fn handler, {_, current} ->
            case handler.handle_key(current, key, 0x02) do
              {:handled, updated} -> {:halt, {:handled, updated}}
              {:passthrough, updated} -> {:cont, {:passthrough, updated}}
            end
          end
        )

      assert {:handled, updated} = result

      if key == ?q do
        assert %MingaEditor.State.QuitPrompt{unsaved: 1} = updated.session.pending_quit
        assert updated.workspace.buffers.active == real_buffer
      else
        refute updated.workspace.buffers.active
      end

      assert Minga.Buffer.dirty?(real_buffer)

      assert MingaEditor.Agent.PromptBuffer.input_text(updated.workspace.agent_ui.panel) ==
               "Retained draft"
    end
  end

  describe "agent scope — mention completion sub-state" do
    setup do
      state = base_state(keymap_scope: :agent, agentic_active: true, input_focused: true)
      ui = PromptBuffer.insert_char(state.workspace.agent_ui, "@")
      state = MingaEditor.Shell.Traditional.Workflow.install_agent_ui(state, ui)

      completion =
        MingaEditor.Agent.MentionCompletion.new(
          ["lib/test.ex", "lib/foo.ex"],
          %MingaEditor.Agent.MentionRanking.Signals{open: ["lib/test.ex", "lib/foo.ex"]},
          0,
          0
        )

      state =
        MingaEditor.Shell.Traditional.Workflow.install_agent_panel(
          state,
          (fn p -> %{p | mention_completion: completion} end).(state.workspace.agent_ui.panel)
        )

      {:ok, state: state}
    end

    test "Tab goes to the popup before it toggles a paste token", %{state: state} do
      ui = PromptBuffer.insert_paste(state.workspace.agent_ui, "one\ntwo\nthree")
      state = MingaEditor.Shell.Traditional.Workflow.install_agent_ui(state, ui)

      assert {:handled, updated} = walk_surface_handlers(state, 9, 0)
      assert updated.workspace.agent_ui.panel.mention_completion == nil
      assert [%{expanded: false}] = updated.workspace.agent_ui.panel.pasted_blocks
    end

    test "Tab selects the highlighted file: it goes into the draft as a locked pill and the list closes",
         %{
           state: state
         } do
      assert {:handled, updated} = walk_surface_handlers(state, 9, 0)
      assert updated.workspace.agent_ui.panel.mention_completion == nil
      raw = PromptBuffer.input_text(updated.workspace.agent_ui)
      assert MingaAgent.DraftFileMentions.markers?(raw)
      assert PromptBuffer.expand_text(updated.workspace.agent_ui, raw) == "@lib/test.ex "
    end

    test "Up and Down move the highlight", %{state: state} do
      assert {:handled, down} = walk_surface_handlers(state, 57_353, 0)
      assert down.workspace.agent_ui.panel.mention_completion.selected == 1
      assert {:handled, up} = walk_surface_handlers(down, 57_352, 0)
      assert up.workspace.agent_ui.panel.mention_completion.selected == 0
    end

    test "clicking a row accepts it as Enter does", %{state: state} do
      click = %MingaEditor.Target{
        surface: :agent_prompt_completion,
        intent: :accept,
        generation: 0,
        item_id: "lib/foo.ex"
      }

      # The prompt buffer is a process, so the rejected click runs first.
      stale = MingaEditor.Handlers.GuiActionHandler.dispatch(state, %{click | item_id: "gone.ex"})
      assert stale.workspace.agent_ui.panel.mention_completion != nil
      assert PromptBuffer.input_text(stale.workspace.agent_ui) == "@"

      clicked = MingaEditor.Handlers.GuiActionHandler.dispatch(state, click)
      assert clicked.workspace.agent_ui.panel.mention_completion == nil
      raw = PromptBuffer.input_text(clicked.workspace.agent_ui)
      assert MingaAgent.DraftFileMentions.markers?(raw)
      assert PromptBuffer.expand_text(clicked.workspace.agent_ui, raw) == "@lib/foo.ex "
    end

    test "Enter and Escape clear mention completion", %{state: state} do
      for key <- [13, 27] do
        {:handled, new_state} = walk_surface_handlers(state, key, 0)
        assert new_state.workspace.agent_ui.panel.mention_completion == nil
      end
    end

    test "printable char narrows candidates", %{state: state} do
      {:handled, new_state} = walk_surface_handlers(state, ?f, 0)
      comp = new_state.workspace.agent_ui.panel.mention_completion
      assert comp.prefix == "f"
      assert comp.candidates == ["lib/foo.ex"]
    end

    test "accepting a folder inserts it without a space and keeps completing inside it", %{
      state: state
    } do
      {:handled, state} = walk_surface_handlers(state, ?l, 0)
      assert hd(state.workspace.agent_ui.panel.mention_completion.candidates) == "lib/"

      {:handled, state} = walk_surface_handlers(state, 13, 0)
      comp = state.workspace.agent_ui.panel.mention_completion
      assert PromptBuffer.input_text(state.workspace.agent_ui) == "@lib/"
      assert comp.prefix == "lib/"
      # The folder itself is not offered again, so plain Enter picks a file inside it.
      assert comp.candidates == ["lib/test.ex", "lib/foo.ex"]

      {:handled, state} = walk_surface_handlers(state, 13, 0)
      raw = PromptBuffer.input_text(state.workspace.agent_ui)
      assert MingaAgent.DraftFileMentions.markers?(raw)
      assert PromptBuffer.expand_text(state.workspace.agent_ui, raw) == "@lib/test.ex "
      assert state.workspace.agent_ui.panel.mention_completion == nil
    end

    test "mention only intercepts in insert mode", %{state: state} do
      state =
        MingaEditor.Shell.Traditional.Workflow.install_agent_panel(
          state,
          (fn p -> %{p | input_focused: false} end).(state.workspace.agent_ui.panel)
        )

      {:handled, _new_state} = walk_surface_handlers(state, ?j, 0)
    end
  end

  describe "editor panel — slash command completion sub-state" do
    test "filters commands and accepts without inserting an @ mention" do
      state = base_state(keymap_scope: :editor, panel_visible: true, input_focused: true)

      {:handled, state} = walk_surface_handlers(state, ?/, 0)
      {:handled, state} = walk_surface_handlers(state, ?m, 0)
      {:handled, state} = walk_surface_handlers(state, ?o, 0)
      comp = state.workspace.agent_ui.panel.mention_completion
      assert comp.slash_candidates == [{"model", "Change model and provider"}]

      {:handled, state} = walk_surface_handlers(state, 13, 0)
      assert Minga.Buffer.content(state.workspace.agent_ui.panel.prompt_buffer) == "/model "
      assert state.workspace.agent_ui.panel.mention_completion == nil
    end

    test "re-summons slash completion after the first command character" do
      state = base_state(keymap_scope: :editor, panel_visible: true, input_focused: true)

      {:handled, state} = walk_surface_handlers(state, ?/, 0)
      {:handled, state} = walk_surface_handlers(state, ?m, 0)
      {:handled, state} = walk_surface_handlers(state, ?o, 0)
      {:handled, state} = walk_surface_handlers(state, 27, 0)
      assert state.workspace.agent_ui.panel.mention_completion == nil

      {:handled, state} = walk_surface_handlers(state, ?/, 0)
      comp = state.workspace.agent_ui.panel.mention_completion

      assert Minga.Buffer.content(state.workspace.agent_ui.panel.prompt_buffer) == "/mo"
      assert comp.prefix == "mo"
      assert comp.slash_candidates == [{"model", "Change model and provider"}]
    end
  end

  describe "agent scope — slash command completion sub-state" do
    defp thinking_state do
      {:ok, session} = Minga.Test.StubServer.start_link(notify: self())

      state =
        base_state(keymap_scope: :agent, input_focused: true)
        |> mount_conversation(session)

      MingaEditor.Shell.Traditional.Workflow.install_agent_panel(state, %{
        state.workspace.agent_ui.panel
        | thinking_options: ["off", "low", "high"],
          thinking_level: "off"
      })
    end

    defp type_keys(state, keys) do
      Enum.reduce(keys, state, fn key, acc ->
        {:handled, acc} = walk_surface_handlers(acc, key, 0)
        acc
      end)
    end

    test "choosing thinking lists the model's levels, the current one marked, and Enter sets one" do
      state = thinking_state() |> type_keys([?/, ?t, ?h, 13])

      comp = state.workspace.agent_ui.panel.mention_completion
      assert Minga.Buffer.content(state.workspace.agent_ui.panel.prompt_buffer) == "/thinking "
      assert Enum.map(comp.slash_candidates, &elem(&1, 0)) == ["off", "low", "high"]
      assert Enum.map(comp.slash_presentation, & &1.tag) == ["current", "", ""]

      assert MingaEditor.Agent.MentionCompletion.key_hints(comp) == [
               {"↑↓", "move"},
               {"⇥", "select"},
               {"↩", "set"},
               {"esc", "close"}
             ]

      state = type_keys(state, [57_353, 13])

      state = %{state | frontend: %{state.frontend | rendering: :disabled}}

      assert_receive {:agent_event, session, {:thinking_level_result, {:set, "low", :ok}} = event}
      state = MingaEditor.Agent.Events.dispatch(state, session, event)

      assert_receive {:stub_system_message, "Thinking: low", _level}
      assert state.workspace.agent_ui.panel.thinking_level == "low"
      assert state.workspace.agent_ui.panel.mention_completion == nil
      assert Minga.Buffer.content(state.workspace.agent_ui.panel.prompt_buffer) == ""
    end

    test "Tab fills a thinking level in without setting it" do
      state = thinking_state() |> type_keys([?/, ?t, ?h, 9, 57_353, 57_353, 9])

      assert Minga.Buffer.content(state.workspace.agent_ui.panel.prompt_buffer) ==
               "/thinking high "

      assert state.workspace.agent_ui.panel.mention_completion == nil
      refute_received {:stub_system_message, "Thinking: " <> _, _level}
    end

    test "re-summons slash completion inside a partially typed command token" do
      state = base_state(keymap_scope: :agent, agentic_active: true, input_focused: true)

      {:handled, state} = walk_surface_handlers(state, ?/, 0)
      {:handled, state} = walk_surface_handlers(state, ?m, 0)
      {:handled, state} = walk_surface_handlers(state, ?o, 0)
      {:handled, state} = walk_surface_handlers(state, 27, 0)
      assert state.workspace.agent_ui.panel.mention_completion == nil

      {:handled, state} = walk_surface_handlers(state, ?/, 0)
      comp = state.workspace.agent_ui.panel.mention_completion

      assert Minga.Buffer.content(state.workspace.agent_ui.panel.prompt_buffer) == "/mo"
      assert comp.prefix == "mo"
      assert comp.slash_candidates == [{"model", "Change model and provider"}]
    end

    test "typing or accepting model opens provider-labelled argument suggestions and filters the current query" do
      alias MingaAgent.{ModelCandidate, ModelSelection}
      alias MingaAgent.Test.{ModelPickerSession, ModelSelectionFixture}
      alias MingaEditor.Agent.SlashModelCompletion
      alias MingaEditor.Agent.ConnectionAction
      alias MingaAgent.Session.{ConnectionSnapshot, ConnectionTarget}
      alias MingaEditor.Agent.UIState
      alias MingaEditor.Commands.AgentSubStates
      alias MingaEditor.Input.AgentPanel
      alias MingaEditor.Shell.Traditional.Workflow
      alias MingaEditor.Effect.Outcome
      alias MingaEditor.EffectScheduler

      selections = [
        ModelSelectionFixture.selection(
          model_id: "sol",
          display_name: "Sol",
          model_provider: "openai"
        ),
        ModelSelectionFixture.selection(
          model_id: "sonnet",
          display_name: "Sonnet",
          model_provider: "anthropic"
        )
      ]

      candidates =
        Enum.map(selections, &%ModelCandidate{selection: &1, favorite: false, current: false})

      session = start_supervised!({ModelPickerSession, candidates})
      tasks = start_supervised!({Task.Supervisor, []})
      scheduler = start_supervised!({EffectScheduler, task_supervisor: tasks})
      :ok = EffectScheduler.attach(scheduler, self())

      for origin <- [:typed, :accepted, :pasted] do
        state =
          base_state(keymap_scope: :agent, input_focused: true) |> mount_conversation(session)

        state = %{
          state
          | effect_scheduler: scheduler,
            frontend: %{state.frontend | rendering: :disabled}
        }

        state =
          case origin do
            :typed ->
              walk_keys(state, Enum.map(~c"/model ", &{&1, 0}))

            :accepted ->
              walk_keys(state, [{?/, 0}, {?m, 0}, {?o, 0}, {13, 0}])

            :pasted ->
              assert {:handled, pasted} = AgentPanel.handle_paste(state, "/model ")
              pasted
          end

        assert PromptBuffer.input_text(state.workspace.agent_ui) == "/model "

        # Typing continues while the inventory is being discovered.
        assert {:handled, state} = AgentPanel.handle_paste(state, "ant")

        assert_receive {:effect_result, ^scheduler,
                        %Outcome{request: %{effect: %SlashModelCompletion{}}} = outcome}

        assert {:noreply, state} =
                 MingaEditor.handle_info({:effect_result, scheduler, outcome}, state)

        assert [{"Sonnet", "200k context"}] =
                 state.workspace.agent_ui.panel.mention_completion.slash_candidates

        state = walk_keys(state, [{?z, 0}])
        assert state.workspace.agent_ui.panel.mention_completion.candidates == []
        state = walk_keys(state, [{127, 0}, {127, 0}, {127, 0}, {127, 0}])
        assert [_, _] = state.workspace.agent_ui.panel.mention_completion.candidates

        selected = Enum.at(selections, 1)
        selected_id = ModelSelection.id(selected)
        completion = state.workspace.agent_ui.panel.mention_completion
        assert Enum.at(completion.candidates, completion.selected) == "model #{selected_id}"

        state = walk_keys(state, [{57_352, 0}])
        completion = state.workspace.agent_ui.panel.mention_completion
        assert Enum.at(completion.candidates, completion.selected) != "model #{selected_id}"

        state = walk_keys(state, [{57_353, 0}])
        completion = state.workspace.agent_ui.panel.mention_completion
        assert Enum.at(completion.candidates, completion.selected) == "model #{selected_id}"

        state = walk_keys(state, Enum.map(~c"sonnetjunk", &{&1, 0}))
        Minga.Buffer.move_to(state.workspace.agent_ui.panel.prompt_buffer, {0, 13})
        state = AgentSubStates.refresh_model_argument(state)
        assert PromptBuffer.input_text(state.workspace.agent_ui) == "/model sonnetjunk"

        assert [{"Sonnet", "200k context"}] =
                 state.workspace.agent_ui.panel.mention_completion.slash_candidates

        if origin == :pasted do
          target = ConnectionTarget.new(session, "fixture-agent", hd(selections), make_ref())

          connection = %ConnectionSnapshot{
            target: target,
            credential_readiness: :configured,
            model_selection: hd(selections),
            provider_phase: :running,
            operation: :idle,
            problem: nil
          }

          state =
            Workflow.install_agent_ui(
              state,
              UIState.project_connection(state.workspace.agent_ui, connection)
            )

          agent = MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)

          state =
            Workflow.install_agent_state(
              state,
              AgentState.project_continue_target(
                agent,
                session,
                {"fixture-agent", "stopped-turn"}
              )
            )

          state = walk_keys(state, [{13, 0}])

          assert_receive {:effect_result, ^scheduler,
                          %Outcome{
                            request: %{effect: %ConnectionAction{intent: {:model, ^selected_id}}},
                            value: {:completed, :applied}
                          }}

          assert PromptBuffer.input_text(state.workspace.agent_ui) == ""
        else
          state = walk_keys(state, [{9, 0}])
          assert PromptBuffer.input_text(state.workspace.agent_ui) == "/model #{selected_id} "
          assert state.workspace.agent_ui.panel.mention_completion == nil
        end
      end
    end

    test "horizontal arrows edit the query cursor rather than inserting special key codepoints" do
      state = base_state(keymap_scope: :agent, agentic_active: true, input_focused: true)
      state = focus_prompt(state, "/model sol")
      buffer = state.workspace.agent_ui.panel.prompt_buffer
      Minga.Buffer.move_to(buffer, {0, 10})

      for key <- [57_350, 0xF702] do
        completion = %{
          prefix: "model sol",
          all_files: [],
          candidates: [],
          selected: 0,
          anchor_line: 0,
          anchor_col: 0,
          slash_candidates: [],
          model_session: self(),
          model_lookup: {:ready, self(), []},
          model_revision: nil
        }

        state =
          MingaEditor.Shell.Traditional.Workflow.install_agent_panel(state, %{
            state.workspace.agent_ui.panel
            | mention_completion: completion
          })

        Minga.Buffer.move_to(buffer, {0, 10})
        state = walk_keys(state, [{key, 0}])
        assert PromptBuffer.input_text(state.workspace.agent_ui) == "/model sol"
        assert PromptBuffer.input_cursor(state.workspace.agent_ui.panel) == {0, 9}
      end
    end

    test "Enter on a bare /model opens the provider-grouped /model completion" do
      alias MingaAgent.ModelCandidate
      alias MingaAgent.Test.{ModelPickerSession, ModelSelectionFixture}
      alias MingaEditor.Agent.SlashModelCompletion
      alias MingaEditor.Effect.Outcome
      alias MingaEditor.EffectScheduler

      candidates = [
        %ModelCandidate{
          selection:
            ModelSelectionFixture.selection(
              model_id: "claude-sonnet-4",
              display_name: "Claude Sonnet 5",
              model_provider: "anthropic",
              request_provider: :anthropic
            ),
          favorite: false,
          current: false
        },
        %ModelCandidate{
          selection:
            ModelSelectionFixture.selection(
              model_id: "gpt-4o",
              display_name: "GPT-4o",
              model_provider: "openai"
            ),
          favorite: false,
          current: false
        }
      ]

      session = start_supervised!({ModelPickerSession, candidates})
      task_supervisor = start_supervised!({Task.Supervisor, []})
      scheduler = start_supervised!({EffectScheduler, task_supervisor: task_supervisor})
      :ok = EffectScheduler.attach(scheduler, self())

      state =
        base_state(keymap_scope: :agent, input_focused: true)
        |> mount_conversation(session)
        |> focus_prompt("/model")

      state = %{
        state
        | effect_scheduler: scheduler,
          frontend: %{state.frontend | rendering: :disabled}
      }

      state = MingaEditor.Commands.Agent.submit_slash_command(state, "/model")
      assert PromptBuffer.input_text(state.workspace.agent_ui) == "/model "
      assert %{model_session: ^session} = state.workspace.agent_ui.panel.mention_completion

      assert_receive {:effect_result, ^scheduler,
                      %Outcome{request: %{effect: %SlashModelCompletion{}}} = outcome}

      assert {:noreply, state} =
               MingaEditor.handle_info({:effect_result, scheduler, outcome}, state)

      comp = state.workspace.agent_ui.panel.mention_completion

      assert [{"Claude Sonnet 5", "200k context"}, {"GPT-4o", "200k context"}] =
               comp.slash_candidates

      assert Enum.map(comp.slash_presentation, & &1.group) == ["Anthropic API", "OpenAI API"]
    end

    test "Right opens a model's thinking levels, Left returns, and Enter switches model and level" do
      alias MingaAgent.ModelCandidate
      alias MingaAgent.Session.{ConnectionSnapshot, ConnectionTarget}
      alias MingaAgent.Test.{ModelPickerSession, ModelSelectionFixture}
      alias MingaEditor.Agent.{ConnectionAction, SlashModelCompletion, UIState}
      alias MingaEditor.Commands.AgentSubStates
      alias MingaEditor.Effect.Outcome
      alias MingaEditor.EffectScheduler
      alias MingaEditor.Shell.Traditional.Workflow

      candidates = [
        %ModelCandidate{
          selection:
            ModelSelectionFixture.selection(
              model_id: "claude-sonnet-4",
              display_name: "Claude Sonnet 5",
              model_provider: "anthropic",
              request_provider: :anthropic
            ),
          favorite: false,
          current: false
        },
        %ModelCandidate{
          selection:
            ModelSelectionFixture.selection(
              model_id: "gpt-4o",
              display_name: "GPT-4o",
              model_provider: "openai"
            ),
          favorite: false,
          current: false
        }
      ]

      session = start_supervised!({ModelPickerSession, candidates})
      task_supervisor = start_supervised!({Task.Supervisor, []})
      scheduler = start_supervised!({EffectScheduler, task_supervisor: task_supervisor})
      :ok = EffectScheduler.attach(scheduler, self())

      events =
        Module.concat(__MODULE__, "RefreshLevelEvents#{System.unique_integer([:positive])}")

      start_supervised!({Registry, keys: :duplicate, name: events}, id: events)
      options = start_supervised!({Minga.Config.Options, name: nil, events_registry: events})

      state =
        base_state(keymap_scope: :agent, input_focused: true)
        |> mount_conversation(session)
        |> focus_prompt("/model ")

      state = %{
        state
        | effect_scheduler: scheduler,
          frontend: %{state.frontend | rendering: :disabled},
          interaction: MingaEditor.State.Interaction.new(options_server: options)
      }

      Minga.Buffer.move_to(state.workspace.agent_ui.panel.prompt_buffer, {0, 7})
      state = AgentSubStates.refresh_model_argument(state)

      assert_receive {:effect_result, ^scheduler,
                      %Outcome{request: %{effect: %SlashModelCompletion{}}} = outcome}

      assert {:noreply, state} =
               MingaEditor.handle_info({:effect_result, scheduler, outcome}, state)

      # Select the second model (GPT-4o) and press Right (→) to open its levels.
      state = walk_keys(state, [{57_353, 0}])
      comp = state.workspace.agent_ui.panel.mention_completion
      assert comp.selected == 1
      assert {"→", "thinking"} in MingaEditor.Agent.MentionCompletion.key_hints(comp)

      state = walk_keys(state, [{57_351, 0}])
      level_comp = state.workspace.agent_ui.panel.mention_completion
      assert %MingaEditor.Agent.ModelChoices{name: "GPT-4o"} = level_comp.model_level_choice

      assert Enum.map(level_comp.slash_candidates, &elem(&1, 0)) == [
               "Off",
               "None",
               "Minimal",
               "Low",
               "Medium",
               "High",
               "XHigh",
               "Max"
             ]

      assert Enum.all?(
               level_comp.slash_presentation,
               &(&1.group == "Thinking · GPT-4o on OpenAI API")
             )

      assert {"←", "back"} in MingaEditor.Agent.MentionCompletion.key_hints(level_comp)

      # Left (←) returns to the model list with GPT-4o still selected.
      state = walk_keys(state, [{57_350, 0}])
      back_comp = state.workspace.agent_ui.panel.mention_completion
      refute Map.has_key?(back_comp, :model_level_choice)
      assert back_comp.selected == 1

      # Re-open levels with Right, move down to a different level, and press Enter to switch model + level.
      state = walk_keys(state, [{57_351, 0}])
      level_comp = state.workspace.agent_ui.panel.mention_completion
      chosen_idx = level_comp.selected

      state = walk_keys(state, [{57_353, 0}])
      moved_comp = state.workspace.agent_ui.panel.mention_completion
      expected_level = Enum.at(moved_comp.candidates, moved_comp.selected)
      assert expected_level != Enum.at(moved_comp.candidates, chosen_idx)

      target =
        ConnectionTarget.new(
          session,
          "fixture-agent",
          moved_comp.model_level_choice.selection,
          make_ref()
        )

      connection = %ConnectionSnapshot{
        target: target,
        credential_readiness: :configured,
        model_selection: moved_comp.model_level_choice.selection,
        provider_phase: :running,
        operation: :idle,
        problem: nil
      }

      state =
        Workflow.install_agent_ui(
          state,
          UIState.project_connection(state.workspace.agent_ui, connection)
        )

      state = walk_keys(state, [{13, 0}])

      assert_receive {:effect_result, ^scheduler,
                      %Outcome{
                        request: %{
                          effect: %ConnectionAction{intent: {:model_level, _, ^expected_level}}
                        },
                        value: {:completed, :applied}
                      }}

      assert PromptBuffer.input_text(state.workspace.agent_ui) == ""
      assert state.workspace.agent_ui.panel.mention_completion == nil
    end

    test "level sub-view ignores typing, backspace, and Tab, preserves state on lookup refresh, and Right is a no-op on single-level models" do
      alias MingaAgent.ModelCandidate
      alias MingaAgent.Test.{ModelPickerSession, ModelSelectionFixture}
      alias MingaEditor.Agent.SlashModelCompletion
      alias MingaEditor.Commands.AgentSubStates
      alias MingaEditor.Effect.Outcome
      alias MingaEditor.EffectScheduler

      single_level =
        put_in(
          ModelSelectionFixture.selection(
            model_id: "plain",
            display_name: "Plain",
            model_provider: "openai"
          ).policy.reasoning,
          %MingaAgent.ModelSelection.Policy.Reasoning{effort: nil, options: []}
        )

      multi_level =
        ModelSelectionFixture.selection(
          model_id: "gpt-4o",
          display_name: "GPT-4o",
          model_provider: "openai"
        )

      candidates = [
        %ModelCandidate{selection: single_level, favorite: false, current: false},
        %ModelCandidate{selection: multi_level, favorite: false, current: false}
      ]

      session = start_supervised!({ModelPickerSession, candidates})
      task_supervisor = start_supervised!({Task.Supervisor, []})
      scheduler = start_supervised!({EffectScheduler, task_supervisor: task_supervisor})
      :ok = EffectScheduler.attach(scheduler, self())

      events =
        Module.concat(__MODULE__, "RefreshLevelEvents#{System.unique_integer([:positive])}")

      start_supervised!({Registry, keys: :duplicate, name: events}, id: events)
      options = start_supervised!({Minga.Config.Options, name: nil, events_registry: events})

      state =
        base_state(keymap_scope: :agent, input_focused: true)
        |> mount_conversation(session)
        |> focus_prompt("/model ")

      state = %{
        state
        | effect_scheduler: scheduler,
          frontend: %{state.frontend | rendering: :disabled},
          interaction: MingaEditor.State.Interaction.new(options_server: options)
      }

      Minga.Buffer.move_to(state.workspace.agent_ui.panel.prompt_buffer, {0, 7})
      state = AgentSubStates.refresh_model_argument(state)

      assert_receive {:effect_result, ^scheduler,
                      %Outcome{request: %{effect: %SlashModelCompletion{}}} = outcome}

      assert {:noreply, state} =
               MingaEditor.handle_info({:effect_result, scheduler, outcome}, state)

      # Single-level model: no Right hint, Right is a no-op.
      comp = state.workspace.agent_ui.panel.mention_completion
      refute Enum.any?(MingaEditor.Agent.MentionCompletion.key_hints(comp), &(elem(&1, 0) == "→"))
      state = walk_keys(state, [{57_351, 0}])
      refute Map.has_key?(state.workspace.agent_ui.panel.mention_completion, :model_level_choice)

      # Move to multi-level GPT-4o and open levels.
      state = walk_keys(state, [{57_353, 0}, {57_351, 0}])

      assert %MingaEditor.Agent.ModelChoices{name: "GPT-4o"} =
               state.workspace.agent_ui.panel.mention_completion.model_level_choice

      # Typing, Backspace, and Tab do not mutate buffer or exit level sub-view.
      state = walk_keys(state, [{?a, 0}, {127, 0}, {9, 0}])
      assert PromptBuffer.input_text(state.workspace.agent_ui) == "/model "

      assert %MingaEditor.Agent.ModelChoices{name: "GPT-4o"} =
               state.workspace.agent_ui.panel.mention_completion.model_level_choice

      # Async discovery refresh preserves the open level sub-view.
      refreshed_entries = MingaEditor.Agent.SlashCommand.model_entries(candidates)
      req_id = make_ref()

      state =
        MingaEditor.Shell.Traditional.Workflow.install_agent_panel(state, %{
          state.workspace.agent_ui.panel
          | mention_completion: %{
              state.workspace.agent_ui.panel.mention_completion
              | model_lookup: {:pending, session, req_id, refreshed_entries}
            }
        })

      assert {:ok, refreshed_state} =
               AgentSubStates.finish_model_lookup(
                 state,
                 session,
                 req_id,
                 {refreshed_entries, nil}
               )

      assert %MingaEditor.Agent.ModelChoices{name: "GPT-4o"} =
               refreshed_state.workspace.agent_ui.panel.mention_completion.model_level_choice

      # Escape closes the popup cleanly.
      esc_state = walk_keys(refreshed_state, [{27, 0}])
      assert esc_state.workspace.agent_ui.panel.mention_completion == nil
    end

    test "marks active model as current, highlights matched letters across provider/model filters, and opens on bare /model" do
      alias MingaAgent.ModelCandidate
      alias MingaAgent.Test.{ModelPickerSession, ModelSelectionFixture}
      alias MingaEditor.Agent.SlashModelCompletion
      alias MingaEditor.Commands.Agent, as: AgentCommands
      alias MingaEditor.Commands.AgentSubStates
      alias MingaEditor.Effect.Outcome
      alias MingaEditor.EffectScheduler

      candidates = [
        %ModelCandidate{
          selection:
            ModelSelectionFixture.selection(
              model_id: "claude-sonnet-4",
              display_name: "Claude Sonnet 5",
              model_provider: "anthropic",
              request_provider: :anthropic
            ),
          favorite: false,
          current: true
        },
        %ModelCandidate{
          selection:
            ModelSelectionFixture.selection(
              model_id: "gpt-4o",
              display_name: "GPT-4o",
              model_provider: "openai"
            ),
          favorite: false,
          current: false
        }
      ]

      session = start_supervised!({ModelPickerSession, candidates})
      task_supervisor = start_supervised!({Task.Supervisor, []})
      scheduler = start_supervised!({EffectScheduler, task_supervisor: task_supervisor})
      :ok = EffectScheduler.attach(scheduler, self())

      state =
        base_state(keymap_scope: :agent, input_focused: true)
        |> mount_conversation(session)
        |> focus_prompt("/model")

      state = %{
        state
        | effect_scheduler: scheduler,
          frontend: %{state.frontend | rendering: :disabled}
      }

      # Submitting bare `/model` opens the provider-grouped model completion list instead of switching.
      state = AgentCommands.submit_slash_command(state, "/model")

      assert_receive {:effect_result, ^scheduler,
                      %Outcome{request: %{effect: %SlashModelCompletion{}}} = outcome}

      assert {:noreply, state} =
               MingaEditor.handle_info({:effect_result, scheduler, outcome}, state)

      comp = state.workspace.agent_ui.panel.mention_completion
      assert comp.prefix == "model "

      assert [%{group: "Anthropic API", tag: claude_tag}, %{group: "OpenAI API", tag: gpt_tag}] =
               comp.slash_presentation

      assert claude_tag =~ ~r/^current · .+ ›$/
      refute gpt_tag =~ "current"

      # Pressing Right on the active multi-level model marks its active thinking level with `current`.
      state = walk_keys(state, [{57_351, 0}])
      level_comp = state.workspace.agent_ui.panel.mention_completion
      assert level_comp.model_level_choice.name == "Claude Sonnet 5"
      assert Enum.count(level_comp.slash_presentation, &(&1.tag == "current")) == 1

      # Left returns to the model list; typing a provider prefix keeps matching models without false name highlights.
      state = walk_keys(state, [{57_350, 0}])
      state = walk_keys(state, Enum.map(~c"anth", &{&1, 0}))

      anth_comp = state.workspace.agent_ui.panel.mention_completion
      assert [{"Claude Sonnet 5", _}] = anth_comp.slash_candidates
      assert [%{group: "Anthropic API", matches: []}] = anth_comp.slash_presentation

      # Typing a model name substring highlights matched letter indices inside the model name.
      state = walk_keys(state, List.duplicate({127, 0}, 4) ++ Enum.map(~c"son", &{&1, 0}))

      son_comp = state.workspace.agent_ui.panel.mention_completion
      assert [{"Claude Sonnet 5", _}] = son_comp.slash_candidates
      assert [%{matches: [7, 8, 9]}] = son_comp.slash_presentation
    end

    test "bare /model from Normal mode transitions to insert, stays active across async lookup, and switches on Enter" do
      alias MingaAgent.ModelCandidate
      alias MingaAgent.Session.{ConnectionSnapshot, ConnectionTarget}
      alias MingaAgent.Test.{ModelPickerSession, ModelSelectionFixture}
      alias MingaEditor.Agent.{ConnectionAction, SlashModelCompletion, UIState}
      alias MingaEditor.Effect.Outcome
      alias MingaEditor.EffectScheduler
      alias MingaEditor.Session.State, as: WorkspaceState
      alias MingaEditor.Shell.Traditional.Workflow

      candidates = [
        %ModelCandidate{
          selection:
            ModelSelectionFixture.selection(
              model_id: "claude-sonnet-4",
              display_name: "Claude Sonnet 5",
              model_provider: "anthropic",
              request_provider: :anthropic
            ),
          favorite: false,
          current: true
        },
        %ModelCandidate{
          selection:
            ModelSelectionFixture.selection(
              model_id: "gpt-4o",
              display_name: "GPT-4o",
              model_provider: "openai"
            ),
          favorite: false,
          current: false
        }
      ]

      session = start_supervised!({ModelPickerSession, candidates})
      task_supervisor = start_supervised!({Task.Supervisor, []})
      scheduler = start_supervised!({EffectScheduler, task_supervisor: task_supervisor})
      :ok = EffectScheduler.attach(scheduler, self())

      state =
        base_state(keymap_scope: :agent, input_focused: true)
        |> mount_conversation(session)
        |> focus_prompt("/model")

      target =
        ConnectionTarget.new(
          session,
          "fixture-agent",
          hd(candidates).selection,
          make_ref()
        )

      connection = %ConnectionSnapshot{
        target: target,
        credential_readiness: :configured,
        model_selection: hd(candidates).selection,
        provider_phase: :running,
        operation: :idle,
        problem: nil
      }

      state =
        Workflow.install_agent_ui(
          state,
          UIState.project_connection(state.workspace.agent_ui, connection)
        )

      state = %{
        state
        | effect_scheduler: scheduler,
          frontend: %{state.frontend | rendering: :disabled},
          workspace: WorkspaceState.transition_mode(state.workspace, :normal)
      }

      # Pressing Enter in Normal mode submits bare /model and opens completion in Insert mode.
      state = walk_keys(state, [{13, 0}])
      assert state.workspace.editing.mode == :insert
      assert state.workspace.agent_ui.panel.input_focused
      assert PromptBuffer.input_text(state.workspace.agent_ui) == "/model "
      assert %{model_session: ^session} = state.workspace.agent_ui.panel.mention_completion

      assert_receive {:effect_result, ^scheduler,
                      %Outcome{request: %{effect: %SlashModelCompletion{}}} = outcome}

      assert {:noreply, state} =
               MingaEditor.handle_info({:effect_result, scheduler, outcome}, state)

      assert [{"Claude Sonnet 5", _}, {"GPT-4o", _}] =
               state.workspace.agent_ui.panel.mention_completion.slash_candidates

      # Pressing Down then Enter switches cleanly instead of clearing completion as :inactive.
      state = walk_keys(state, [{57_353, 0}, {13, 0}])

      assert_receive {:effect_result, ^scheduler,
                      %Outcome{
                        request: %{effect: %ConnectionAction{intent: {:model, _}}},
                        value: {:completed, :applied}
                      }}

      assert PromptBuffer.input_text(state.workspace.agent_ui) == ""
      assert state.workspace.agent_ui.panel.mention_completion == nil
    end

    test "bare /model in CUA mode preserves CUA mode and completes cleanly" do
      alias MingaAgent.ModelCandidate
      alias MingaAgent.Test.{ModelPickerSession, ModelSelectionFixture}
      alias MingaEditor.Agent.SlashModelCompletion
      alias MingaEditor.Effect.Outcome
      alias MingaEditor.EffectScheduler

      events = Module.concat(__MODULE__, "CuaModelEvents#{System.unique_integer([:positive])}")
      start_supervised!({Registry, keys: :duplicate, name: events}, id: events)
      options = start_supervised!({Minga.Config.Options, name: nil, events_registry: events})

      candidates = [
        %ModelCandidate{
          selection:
            ModelSelectionFixture.selection(
              model_id: "claude-sonnet-4",
              display_name: "Claude Sonnet 5",
              model_provider: "anthropic",
              request_provider: :anthropic
            ),
          favorite: false,
          current: true
        },
        %ModelCandidate{
          selection:
            ModelSelectionFixture.selection(
              model_id: "gpt-4o",
              display_name: "GPT-4o",
              model_provider: "openai"
            ),
          favorite: false,
          current: false
        }
      ]

      session = start_supervised!({ModelPickerSession, candidates})
      task_supervisor = start_supervised!({Task.Supervisor, []})
      scheduler = start_supervised!({EffectScheduler, task_supervisor: task_supervisor})
      :ok = EffectScheduler.attach(scheduler, self())

      state =
        base_state(keymap_scope: :agent, input_focused: true)
        |> mount_conversation(session)
        |> focus_prompt("/model")

      state = %{
        state
        | effect_scheduler: scheduler,
          frontend: %{state.frontend | rendering: :disabled},
          interaction:
            MingaEditor.State.Interaction.new(editing_model: :cua, options_server: options),
          workspace: %{state.workspace | editing: %{state.workspace.editing | mode: :cua}}
      }

      {:handled, state} =
        Enum.reduce_while(
          MingaEditor.Input.surface_handlers(state),
          {:passthrough, state},
          fn handler, {_, current} ->
            case handler.handle_key(current, 13, 0) do
              {:handled, updated} -> {:halt, {:handled, updated}}
              {:passthrough, updated} -> {:cont, {:passthrough, updated}}
            end
          end
        )

      assert state.workspace.editing.mode == :cua
      assert PromptBuffer.input_text(state.workspace.agent_ui) == "/model "
      assert %{model_session: ^session} = state.workspace.agent_ui.panel.mention_completion

      assert_receive {:effect_result, ^scheduler,
                      %Outcome{request: %{effect: %SlashModelCompletion{}}} = outcome}

      assert {:noreply, state} =
               MingaEditor.handle_info({:effect_result, scheduler, outcome}, state)

      assert state.workspace.editing.mode == :cua

      assert [{"Claude Sonnet 5", _}, {"GPT-4o", _}] =
               state.workspace.agent_ui.panel.mention_completion.slash_candidates
    end

    test "discovery refresh while drilled into thinking levels updates level state and restores parent model selection on Left" do
      alias MingaAgent.ModelCandidate
      alias MingaAgent.Test.{ModelPickerSession, ModelSelectionFixture}
      alias MingaEditor.Agent.{SlashCommand, SlashModelCompletion}
      alias MingaEditor.Commands.AgentSubStates
      alias MingaEditor.Effect.Outcome
      alias MingaEditor.EffectScheduler

      claude =
        ModelSelectionFixture.selection(
          model_id: "claude-sonnet-4",
          display_name: "Claude Sonnet 5",
          model_provider: "anthropic",
          request_provider: :anthropic
        )

      gpt =
        ModelSelectionFixture.selection(
          model_id: "gpt-4o",
          display_name: "GPT-4o",
          model_provider: "openai"
        )

      extra_claude =
        ModelSelectionFixture.selection(
          model_id: "claude-opus-4",
          display_name: "Claude Opus 4",
          model_provider: "anthropic",
          request_provider: :anthropic
        )

      candidates = [
        %ModelCandidate{selection: claude, favorite: false, current: true},
        %ModelCandidate{selection: gpt, favorite: false, current: false}
      ]

      session = start_supervised!({ModelPickerSession, candidates})
      task_supervisor = start_supervised!({Task.Supervisor, []})
      scheduler = start_supervised!({EffectScheduler, task_supervisor: task_supervisor})
      :ok = EffectScheduler.attach(scheduler, self())

      events =
        Module.concat(__MODULE__, "RefreshLevelEvents#{System.unique_integer([:positive])}")

      start_supervised!({Registry, keys: :duplicate, name: events}, id: events)
      options = start_supervised!({Minga.Config.Options, name: nil, events_registry: events})

      state =
        base_state(keymap_scope: :agent, input_focused: true)
        |> mount_conversation(session)
        |> focus_prompt("/model ")

      state = %{
        state
        | effect_scheduler: scheduler,
          frontend: %{state.frontend | rendering: :disabled},
          interaction: MingaEditor.State.Interaction.new(options_server: options)
      }

      Minga.Buffer.move_to(state.workspace.agent_ui.panel.prompt_buffer, {0, 7})
      state = AgentSubStates.refresh_model_argument(state)

      assert_receive {:effect_result, ^scheduler,
                      %Outcome{request: %{effect: %SlashModelCompletion{}}} = outcome}

      assert {:noreply, state} =
               MingaEditor.handle_info({:effect_result, scheduler, outcome}, state)

      # Select GPT-4o (index 1), open levels, and move from "off" (index 0) down to "low" (index 3).
      state =
        walk_keys(state, [
          {57_353, 0},
          {57_351, 0},
          {57_353, 0},
          {57_353, 0},
          {57_353, 0}
        ])

      comp = state.workspace.agent_ui.panel.mention_completion
      assert comp.model_level_choice.name == "GPT-4o"
      assert Enum.at(comp.candidates, comp.selected) == "low"

      # Refresh prepends another anthropic model (shifting GPT-4o to index 2) and updates GPT-4o to current at "high".
      {:ok, gpt_high} = MingaAgent.ModelSelection.with_reasoning(gpt, "high")

      refreshed_entries =
        SlashCommand.model_entries([
          %ModelCandidate{selection: extra_claude, favorite: false, current: false},
          %ModelCandidate{selection: claude, favorite: false, current: false},
          %ModelCandidate{selection: gpt_high, favorite: false, current: true}
        ])

      req_id = make_ref()

      state =
        MingaEditor.Shell.Traditional.Workflow.install_agent_panel(state, %{
          state.workspace.agent_ui.panel
          | mention_completion: %{
              comp
              | model_lookup: {:pending, session, req_id, refreshed_entries}
            }
        })

      assert {:ok, refreshed_state} =
               AgentSubStates.finish_model_lookup(
                 state,
                 session,
                 req_id,
                 {refreshed_entries, nil}
               )

      refreshed_comp = refreshed_state.workspace.agent_ui.panel.mention_completion
      assert refreshed_comp.model_level_choice.name == "GPT-4o"
      assert refreshed_comp.model_level_choice.current? == true
      assert refreshed_comp.model_level_choice.level == "high"
      assert Enum.at(refreshed_comp.candidates, refreshed_comp.selected) == "low"

      high_index = Enum.find_index(refreshed_comp.candidates, &(&1 == "high"))
      assert Enum.at(refreshed_comp.slash_presentation, high_index).tag == "current"

      # Left returns to the refreshed model list with GPT-4o still highlighted at its shifted index (2).
      back_state = walk_keys(refreshed_state, [{57_350, 0}])
      back_comp = back_state.workspace.agent_ui.panel.mention_completion
      refute Map.has_key?(back_comp, :model_level_choice)
      assert back_comp.selected == 2
      assert Enum.at(back_comp.slash_candidates, 2) |> elem(0) == "GPT-4o"

      # Re-open levels and refresh without GPT-4o: falls back cleanly to the restored model list.
      drilled_again = walk_keys(back_state, [{57_351, 0}])

      missing_entries =
        SlashCommand.model_entries([
          %ModelCandidate{selection: claude, favorite: false, current: true}
        ])

      req_id2 = make_ref()

      drilled_again =
        MingaEditor.Shell.Traditional.Workflow.install_agent_panel(drilled_again, %{
          drilled_again.workspace.agent_ui.panel
          | mention_completion: %{
              drilled_again.workspace.agent_ui.panel.mention_completion
              | model_lookup: {:pending, session, req_id2, missing_entries}
            }
        })

      assert {:ok, fallback_state} =
               AgentSubStates.finish_model_lookup(
                 drilled_again,
                 session,
                 req_id2,
                 {missing_entries, nil}
               )

      fallback_comp = fallback_state.workspace.agent_ui.panel.mention_completion
      refute Map.has_key?(fallback_comp, :model_level_choice)
      assert [{"Claude Sonnet 5", _}] = fallback_comp.slash_candidates
    end
  end

  describe "editor scope — panel mention completion" do
    setup do
      state =
        base_state(
          keymap_scope: :editor,
          panel_visible: true,
          input_focused: true
        )

      completion = %{
        prefix: "@",
        all_files: ["lib/test.ex"],
        candidates: ["lib/test.ex"],
        selected: 0,
        anchor_line: 0,
        anchor_col: 0
      }

      state =
        MingaEditor.Shell.Traditional.Workflow.install_agent_panel(
          state,
          (fn p -> %{p | mention_completion: completion} end).(state.workspace.agent_ui.panel)
        )

      {:ok, state: state}
    end

    test "mention completion intercepts keys in editor panel too", %{state: state} do
      {:handled, new_state} = walk_surface_handlers(state, 27, 0)
      assert new_state.workspace.agent_ui.panel.mention_completion == nil
    end
  end

  describe "composer file mentions (#6702)" do
    defp project_state(tmp_dir, files) do
      project = start_supervised!({Minga.Project, name: nil})
      {:ok, root} = Minga.Project.Root.directory(tmp_dir)

      snapshot =
        root
        |> Minga.Project.WorkspaceSnapshot.activate()
        |> Minga.Project.WorkspaceSnapshot.complete_rebuild(files)

      :sys.replace_state(project, fn s -> %{s | workspace: snapshot} end)

      state = base_state(keymap_scope: :agent, agentic_active: true, input_focused: true)

      conv =
        state.conversations
        |> Map.fetch!("fixture-agent")
        |> Map.merge(%{project_root: root.path, working_folder: {:project, root.path}})

      %{
        state
        | interaction: %{state.interaction | project_server: project},
          workspace: %{state.workspace | editing: %{state.workspace.editing | mode: :insert}},
          conversations: Map.put(state.conversations, "fixture-agent", conv)
      }
    end

    defp reset_composer(state) do
      buf = state.workspace.agent_ui.panel.prompt_buffer
      Minga.Buffer.replace_content(buf, "")
      Minga.Buffer.move_to(buf, {0, 0})

      MingaEditor.Shell.Traditional.Workflow.install_agent_panel(
        state,
        %{state.workspace.agent_ui.panel | mention_completion: nil}
      )
    end

    defp type_text(state, text) do
      Enum.reduce(String.to_charlist(text), state, fn cp, acc ->
        {:handled, next} = walk_surface_handlers(acc, cp, 0)
        next
      end)
    end

    test "backticks and fenced code do not open mention completion, while closed spans allow it",
         %{
           tmp_dir: dir
         } do
      state = project_state(dir, ["lib/minga/buffer/author.ex"])

      for input <- ["`@", "`foo @", "```\nfoo @"] do
        fresh = reset_composer(state)

        assert type_text(fresh, input).workspace.agent_ui.panel.mention_completion == nil,
               "expected no popup for #{inspect(input)}"
      end

      assert type_text(reset_composer(state), "`foo` @").workspace.agent_ui.panel.mention_completion !=
               nil
    end

    test "typing a matching path locks on delimiter into a pill deleted atomically by one Backspace",
         %{
           tmp_dir: dir
         } do
      state = project_state(dir, ["lib/minga/buffer/author.ex"])

      typing = type_text(state, "see @lib/minga/buffer/author.ex")

      refute MingaAgent.DraftFileMentions.markers?(
               PromptBuffer.input_text(typing.workspace.agent_ui)
             )

      locked = type_text(typing, " ")
      assert locked.workspace.agent_ui.panel.mention_completion == nil
      raw = PromptBuffer.input_text(locked.workspace.agent_ui)
      assert MingaAgent.DraftFileMentions.markers?(raw)

      assert PromptBuffer.expand_text(locked.workspace.agent_ui, raw) ==
               "see @lib/minga/buffer/author.ex "

      # Remove the trailing space, then one Backspace deletes the entire locked pill atomically.
      {:handled, without_space} = walk_surface_handlers(locked, 127, 0)
      {:handled, after_bs} = walk_surface_handlers(without_space, 127, 0)
      assert PromptBuffer.input_text(after_bs.workspace.agent_ui) == "see "

      # Removing via capsule × action deletes a newly locked marker atomically.
      relocked = type_text(after_bs, "@lib/minga/buffer/author.ex ")
      relocked_raw = PromptBuffer.input_text(relocked.workspace.agent_ui)

      [object_id] =
        MingaAgent.DraftFileMentions.live_ids(
          relocked.workspace.agent_ui.panel.draft_file_mentions,
          relocked_raw
        )

      after_remove = MingaEditor.Agent.InlineObjects.run(relocked, object_id, :remove)
      assert PromptBuffer.input_text(after_remove.workspace.agent_ui) == "see  "
    end

    test "a matching prefix with a longer sibling stays editable until Space locks it", %{
      tmp_dir: dir
    } do
      state = project_state(dir, ["lib/foo", "lib/foo.ex"])

      typing = type_text(state, "@lib/foo")

      refute MingaAgent.DraftFileMentions.markers?(
               PromptBuffer.input_text(typing.workspace.agent_ui)
             )

      assert typing.workspace.agent_ui.panel.mention_completion != nil

      spaced = type_text(typing, " ")
      raw = PromptBuffer.input_text(spaced.workspace.agent_ui)
      assert MingaAgent.DraftFileMentions.markers?(raw)
      assert PromptBuffer.expand_text(spaced.workspace.agent_ui, raw) == "@lib/foo "
      assert spaced.workspace.agent_ui.panel.mention_completion == nil
    end

    test "editing inside an unresolved mention reopens completion and accepting replaces the whole token",
         %{
           tmp_dir: dir
         } do
      state = project_state(dir, ["lib/minga/buffer/author.ex"])

      typed = type_text(state, "see @lib/minga/author.ex tail")
      assert typed.workspace.agent_ui.panel.mention_completion == nil

      # Move cursor inside `@lib/minga/author.ex` right before `.ex` (col 21).
      buf = typed.workspace.agent_ui.panel.prompt_buffer
      Minga.Buffer.move_to(buf, {0, byte_size("see @lib/minga/author")})
      # Cursor movement alone does not reopen completion.
      assert typed.workspace.agent_ui.panel.mention_completion == nil

      # Backspace inside the token reopens completion without retyping `@`.
      {:handled, edited} = walk_surface_handlers(typed, 127, 0)
      comp = edited.workspace.agent_ui.panel.mention_completion
      assert comp != nil
      assert comp.prefix == "lib/minga/autho"

      # Escape dismisses completion.
      {:handled, dismissed} = walk_surface_handlers(edited, 27, 0)
      assert dismissed.workspace.agent_ui.panel.mention_completion == nil

      # Typing `r` reopens/refreshes completion and accepting replaces the entire token including `.ex`.
      reopened = type_text(dismissed, "r")
      assert reopened.workspace.agent_ui.panel.mention_completion != nil
      {:handled, accepted} = walk_surface_handlers(reopened, 13, 0)
      raw = PromptBuffer.input_text(accepted.workspace.agent_ui)
      assert MingaAgent.DraftFileMentions.markers?(raw)

      assert PromptBuffer.expand_text(accepted.workspace.agent_ui, raw) ==
               "see @lib/minga/buffer/author.ex tail"
    end

    test "paste strips smuggled file-mention markers and draft_snapshot expands pills with shifted cursor",
         %{
           tmp_dir: dir
         } do
      state = project_state(dir, ["lib/minga/buffer/author.ex"])
      locked = type_text(state, "a @lib/minga/buffer/author.ex ")
      raw = PromptBuffer.input_text(locked.workspace.agent_ui)

      [id] =
        MingaAgent.DraftFileMentions.live_ids(
          locked.workspace.agent_ui.panel.draft_file_mentions,
          raw
        )

      marker = MingaAgent.DraftFileMentions.marker(id)

      pasted = PromptBuffer.insert_paste(locked.workspace.agent_ui, "x#{marker}y")
      assert PromptBuffer.input_text(pasted) == raw <> "xy"

      {:ok, snap} = PromptBuffer.draft_snapshot(locked.workspace.agent_ui, [])
      assert snap.text == "a @lib/minga/buffer/author.ex xy"
      assert snap.cursor == {0, byte_size("a @lib/minga/buffer/author.ex xy")}
    end

    test "scratch conversations do not leak the active project's file catalog", %{tmp_dir: dir} do
      state = project_state(dir, ["lib/minga/buffer/author.ex"])

      scratch =
        state.conversations
        |> Map.fetch!("fixture-agent")
        |> Map.merge(%{project_root: nil, working_folder: {:scratch, dir}})

      state = %{state | conversations: Map.put(state.conversations, "fixture-agent", scratch)}

      assert {nil, []} = MingaEditor.Agent.MentionSignals.catalog(state)
    end

    test "second mention on the same line completes and locks into a second pill", %{tmp_dir: dir} do
      state = project_state(dir, ["lib/first.ex", "lib/second.ex"])

      typed = type_text(state, "see @lib/first.ex and @lib/second.ex ")
      raw = PromptBuffer.input_text(typed.workspace.agent_ui)
      mentions = typed.workspace.agent_ui.panel.draft_file_mentions
      assert length(MingaAgent.DraftFileMentions.live_ids(mentions, raw)) == 2

      assert PromptBuffer.expand_text(typed.workspace.agent_ui, raw) ==
               "see @lib/first.ex and @lib/second.ex "
    end

    test "multibyte prefix before a mention completes and locks cleanly", %{tmp_dir: dir} do
      state = project_state(dir, ["lib/first.ex"])
      typed = type_text(state, "café @lib/first.ex ")
      raw = PromptBuffer.input_text(typed.workspace.agent_ui)
      mentions = typed.workspace.agent_ui.panel.draft_file_mentions
      assert length(MingaAgent.DraftFileMentions.live_ids(mentions, raw)) == 1
      assert PromptBuffer.expand_text(typed.workspace.agent_ui, raw) == "café @lib/first.ex "
    end

    test "typing a longer unindexed sibling past a catalogued file resolves the full typed path",
         %{tmp_dir: dir} do
      File.write!(Path.join(dir, "package.json"), "{\"name\":\"catalog\"}")
      File.write!(Path.join(dir, "package.json.bak"), "{\"name\":\"backup\"}")
      {:ok, root} = Minga.Project.Root.directory(dir)

      # Only package.json is in the catalog; package.json.bak is unindexed (e.g. gitignored).
      state = project_state(dir, ["package.json"])
      typed = type_text(state, "Look at @package.json.bak ")
      raw = PromptBuffer.input_text(typed.workspace.agent_ui)

      refute MingaAgent.DraftFileMentions.markers?(raw)

      {expanded, mentions} = PromptBuffer.expand_with_mentions(typed.workspace.agent_ui, raw)
      assert [%{path: "package.json.bak"}] = mentions

      assert {:ok, resolved} =
               MingaAgent.FileMention.resolve_prompt(expanded, root, mentions: mentions)

      assert resolved =~ "backup"
      refute resolved =~ "catalog"
    end

    test "pasting a valid mention refreshes mention_statuses instead of leaving it unchecked", %{
      tmp_dir: dir
    } do
      state = project_state(dir, ["lib/first.ex"])
      pasted = MingaEditor.Commands.Agent.input_paste(state, "Look at @lib/first.ex")
      assert pasted.workspace.agent_ui.panel.mention_statuses == %{"lib/first.ex" => :valid}
    end

    test "folder-backed conversation in a different directory stays isolated and unindexed when typing",
         %{tmp_dir: dir} do
      project_dir = Path.join(dir, "project")
      other_dir = Path.join(dir, "other")
      File.mkdir_p!(project_dir)
      File.mkdir_p!(other_dir)

      state = project_state(project_dir, ["notes.md"])

      conv =
        state.conversations
        |> Map.fetch!("fixture-agent")
        |> Map.merge(%{
          project_root: other_dir,
          working_folder: {:folder, other_dir},
          launch_folder: {{:folder, other_dir}, {:ok, other_dir, :local}}
        })

      state = %{state | conversations: Map.put(state.conversations, "fixture-agent", conv)}

      assert {^other_dir, []} = MingaEditor.Agent.MentionSignals.catalog(state)
      typed = type_text(state, "@notes ")

      refute MingaAgent.DraftFileMentions.markers?(
               PromptBuffer.input_text(typed.workspace.agent_ui)
             )

      assert typed.workspace.agent_ui.panel.mention_statuses == %{"notes" => :invalid}
    end
  end
end
