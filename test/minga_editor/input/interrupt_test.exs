defmodule MingaEditor.Input.InterruptTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Editing.Completion
  alias Minga.Mode
  alias Minga.Project.FileTree
  alias MingaEditor.Agent.UIState
  alias Minga.Keymap.Bindings
  alias MingaEditor.Shell.Traditional.OutputDrawerWorkflow
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.HoverPopup
  alias MingaEditor.Input
  alias MingaEditor.Input.Interrupt
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.HoverPopupWorkflow
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.SidebarWorkflow
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.Shell.Traditional.WhichKeyWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.ExtensionSurfaces
  alias MingaEditor.State.Feedback
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.State.ModalOverlay
  alias MingaEditor.State.OperationFeedback
  alias MingaEditor.State.ModalOverlay.Completion, as: CompletionPayload
  alias MingaEditor.State.ModalOverlay.Conflict, as: ConflictPayload
  alias MingaEditor.State.ModalOverlay.Picker, as: PickerPayload
  alias MingaEditor.State.ModalOverlay.Prompt, as: PromptPayload
  alias MingaEditor.State.Picker
  alias MingaEditor.State.Prompt, as: PromptState
  alias MingaEditor.State.Windows
  alias MingaEditor.VimState
  alias MingaEditor.Window

  @ctrl_g 7

  defp base_state(opts \\ []) do
    buf_opts = Keyword.get(opts, :buffer_opts, content: "hello\nworld")
    buf = start_supervised!({BufferProcess, buf_opts}, id: {:interrupt_buffer, make_ref()})

    state = %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: self()},
      workspace: %MingaEditor.Session.State{
        editing: VimState.new(),
        buffers: %Buffers{
          active: buf,
          list: [buf],
          active_index: 0
        }
      },
      interaction: %MingaEditor.State.Interaction{}
    }

    case Keyword.fetch(opts, :sidebar_registry) do
      {:ok, table} -> %{state | extension_surfaces: %ExtensionSurfaces{sidebar_registry: table}}
      :error -> state
    end
  end

  defp install_shell_state(state, shell_state) do
    %{state | shell_runtime: Runtime.install_traditional_state(state.shell_runtime, shell_state)}
  end

  defp with_active_buffer_window(state) do
    window = Window.new(1, state.workspace.buffers.active, 24, 80)
    windows = %Windows{map: %{1 => window}, active: 1, next_id: 2}
    %{state | workspace: %{state.workspace | windows: windows}}
  end

  defp with_active_agent_window(state) do
    window = Window.new_agent_chat(1, "fixture-agent", MingaEditor.Viewport.new(24, 80), nil)
    windows = %Windows{map: %{1 => window}, active: 1, next_id: 2}
    %{state | workspace: %{state.workspace | windows: windows}}
  end

  @spec open_modal_variant(EditorState.t(), ModalOverlay.variant()) :: EditorState.t()
  defp open_modal_variant(state, :picker) do
    picker = MingaEditor.UI.Picker.new([%MingaEditor.UI.Picker.Item{id: "x", label: "x"}])
    ModalWorkflow.open(state, {:picker, PickerPayload.new(%Picker{picker: picker})})
  end

  defp open_modal_variant(state, :prompt) do
    prompt = %PromptState{handler: __MODULE__, text: "query", cursor: 5, label: "Find"}
    ModalWorkflow.open(state, {:prompt, PromptPayload.new(prompt)})
  end

  defp open_modal_variant(state, :completion) do
    completion = %Completion{items: [], trigger_position: {0, 0}}

    %{state | workspace: SessionState.transition_mode(state.workspace, :insert)}
    |> ModalWorkflow.open({:completion, CompletionPayload.new(1, completion: completion)})
  end

  defp open_modal_variant(state, :conflict) do
    ModalWorkflow.open(
      state,
      {:conflict, ConflictPayload.new(state.workspace.buffers.active, "/tmp/test.txt")}
    )
  end

  @spec dirty_interrupt_axes(EditorState.t()) :: {EditorState.t(), HoverPopup.t()}
  defp dirty_interrupt_axes(state) do
    hover = HoverPopup.new("hover docs", 3, 4)

    mode_state = %{
      Mode.initial_state()
      | leader_node: %{?a => :noop},
        prefix_node: %{?b => :noop},
        pending: :replace,
        count: 2
    }

    vim = %{state.workspace.editing | mode: :insert, mode_state: mode_state}

    state = %{
      state
      | workspace: %{state.workspace | keymap_scope: :agent, editing: vim}
    }

    state = WhichKeyWorkflow.begin(state, %{}, [])
    state = WhichKeyWorkflow.reveal(state, state.shell_runtime.state.whichkey.generation)

    {:prefix, prefix} = Bindings.lookup(Minga.Keymap.Scope.Agent.keymap(:normal, []), {?g, 0})

    state =
      state
      |> MingaEditor.Shell.Traditional.NoticeWorkflow.publish("stale status")
      |> HoverPopupWorkflow.show(hover)
      |> then(fn state ->
        MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
          state,
          UIState.set_prefix(state.workspace.agent_ui, prefix)
        )
      end)

    {state, hover}
  end

  @spec assert_known_good_after_interrupt(EditorState.t(), HoverPopup.t()) :: true
  defp assert_known_good_after_interrupt(state, _hover) do
    assert state.workspace.keymap_scope == :editor
    assert state.workspace.editing.mode == :normal
    assert state.workspace.editing.mode_state == Mode.initial_state()
    assert Runtime.state(state.shell_runtime).modal == :none
    assert Runtime.state(state.shell_runtime).whichkey.node == nil
    assert Runtime.state(state.shell_runtime).whichkey.show == false
    assert UIState.pending_prefix(state.workspace.agent_ui) == nil
    assert state.shell_runtime.state.notice.message == nil
    assert state.shell_runtime.state.hover_popup == nil
  end

  describe "Ctrl-G basics" do
    test "handles both physical Ctrl-G and legacy BEL" do
      state = base_state()

      for {codepoint, modifiers} <- [{?g, Input.mod_ctrl()}, {@ctrl_g, 0}] do
        assert {:handled, new_state} = Interrupt.handle_key(state, codepoint, modifiers)
        assert new_state == Interrupt.interrupt(state)
      end
    end

    test "passes through for any other key" do
      state = base_state()
      assert {:passthrough, ^state} = Interrupt.handle_key(state, ?j, 0)
    end

    test "passes through other modifier combinations" do
      state = base_state()

      for modifiers <- 0..15, modifiers != Input.mod_ctrl() do
        assert {:passthrough, ^state} = Interrupt.handle_key(state, ?g, modifiers)
      end

      for modifiers <- 1..15 do
        assert {:passthrough, ^state} = Interrupt.handle_key(state, @ctrl_g, modifiers)
      end
    end

    test "in clean state, Ctrl-G is a no-op that still returns :handled" do
      state = base_state()
      assert {:handled, new_state} = Interrupt.handle_key(state, @ctrl_g, 0)
      assert new_state.workspace.keymap_scope == :editor
      assert new_state.workspace.editing.mode == :normal
      assert Runtime.state(new_state.shell_runtime).modal == :none
      assert Runtime.state(new_state.shell_runtime).whichkey.node == nil
    end
  end

  describe "scope reset" do
    test "resets :agent scope to :editor" do
      state = base_state()
      state = %{state | workspace: SessionState.set_keymap_scope(state.workspace, :agent)}

      assert {:handled, new_state} = Interrupt.handle_key(state, @ctrl_g, 0)
      assert new_state.workspace.keymap_scope == :editor
    end

    test "resets :file_tree scope to :editor" do
      state = base_state()
      state = %{state | workspace: SessionState.set_keymap_scope(state.workspace, :file_tree)}

      assert {:handled, new_state} = Interrupt.handle_key(state, @ctrl_g, 0)
      assert new_state.workspace.keymap_scope == :editor
    end

    test "leaves :editor scope unchanged" do
      state = base_state()
      assert state.workspace.keymap_scope == :editor
      assert {:handled, new_state} = Interrupt.handle_key(state, @ctrl_g, 0)
      assert new_state.workspace.keymap_scope == :editor
    end

    test "derives :editor from an active buffer window despite stale owner scopes" do
      for stale_scope <- [:file_tree, :git_status, :agent] do
        state =
          base_state()
          |> with_active_buffer_window()
          |> then(fn state ->
            %{state | workspace: SessionState.set_keymap_scope(state.workspace, stale_scope)}
          end)

        assert {:handled, new_state} = Interrupt.handle_key(state, @ctrl_g, 0)
        assert new_state.workspace.keymap_scope == :editor
      end
    end

    test "derives :agent from an active agent chat window" do
      state =
        base_state()
        |> with_active_agent_window()
        |> then(fn state ->
          %{state | workspace: SessionState.set_keymap_scope(state.workspace, :editor)}
        end)

      assert {:handled, new_state} = Interrupt.handle_key(state, @ctrl_g, 0)
      assert new_state.workspace.keymap_scope == :agent
    end
  end

  describe "focus owner reset" do
    test "blurs focused output without hiding it or resetting the preset or height" do
      state = OutputDrawerWorkflow.open(base_state(), :warnings)
      {offer, stream} = OutputDrawerWorkflow.target(state)
      state = OutputDrawerWorkflow.click(state, offer, stream, {:resize, 45})

      assert {:handled, new_state} = Interrupt.handle_key(state, @ctrl_g, 0)

      assert %{title: "Warnings", height_percent: 45, focused: false} =
               TraditionalState.output_drawer(
                 Runtime.state(new_state.shell_runtime),
                 new_state.render.message_store
               )
    end

    test "does not open hidden output" do
      assert {:handled, new_state} = Interrupt.handle_key(base_state(), @ctrl_g, 0)
      assert OutputDrawerWorkflow.target(new_state) == nil
    end

    test "blurs focused agent prompt without clearing draft text" do
      prompt =
        start_supervised!({BufferProcess, content: "draft"}, id: {:prompt_buffer, make_ref()})

      agent_ui = UIState.new() |> UIState.attach_prompt_buffer(prompt)
      agent_ui = %{agent_ui | panel: %{agent_ui.panel | visible: true, input_focused: true}}

      state = MingaEditor.Shell.Traditional.Workflow.install_agent_ui(base_state(), agent_ui)

      assert {:handled, new_state} = Interrupt.handle_key(state, @ctrl_g, 0)
      assert new_state.workspace.agent_ui.panel.visible == true
      assert new_state.workspace.agent_ui.panel.input_focused == false
      assert BufferProcess.content(new_state.workspace.agent_ui.panel.prompt_buffer) == "draft"
    end

    test "unfocuses file tree and normalizes local interactions" do
      for interaction <- [
            :browse,
            :help,
            :filtering,
            {:editing,
             %{
               index: 0,
               text: "x",
               type: :rename,
               original_name: "old",
               source_path: "/tmp/old",
               token: 42
             }}
          ] do
        file_tree =
          %FileTreeState{}
          |> FileTreeState.open(FileTree.new(File.cwd!(), width: 24), nil)
          |> Map.put(:interaction, interaction)

        state = base_state()
        state = %{state | workspace: SessionState.set_file_tree(state.workspace, file_tree)}

        assert {:handled, new_state} = Interrupt.handle_key(state, @ctrl_g, 0)
        assert FileTreeState.visible?(new_state.workspace.file_tree)
        refute FileTreeState.focused?(new_state.workspace.file_tree)
        assert new_state.workspace.file_tree.interaction == :browse
      end
    end

    test "does not make hidden file tree visible" do
      file_tree = %FileTreeState{}
      state = base_state()
      state = %{state | workspace: SessionState.set_file_tree(state.workspace, file_tree)}

      assert {:handled, new_state} = Interrupt.handle_key(state, @ctrl_g, 0)
      refute FileTreeState.visible?(new_state.workspace.file_tree)
    end

    test "clears registered sidebar focus while preserving visibility" do
      table = Module.concat(__MODULE__, "Sidebar#{System.unique_integer([:positive])}")
      start_supervised!({Sidebar, name: table})

      assert :ok =
               Sidebar.register(table, {:extension, :alpha}, %{
                 id: "outline",
                 display_name: "Outline",
                 visible?: true,
                 focused?: true
               })

      state =
        base_state(sidebar_registry: table)
        |> SidebarWorkflow.select("outline")

      assert SidebarWorkflow.active_id(state) == "outline"

      assert {:handled, new_state} = Interrupt.handle_key(state, @ctrl_g, 0)
      assert Sidebar.get(table, "outline").visible?
      refute Sidebar.get(table, "outline").focused?
      assert SidebarWorkflow.active_id(new_state) == nil
    end

    test "cancels pending TUI space leader timer" do
      timer = Process.send_after(self(), :stale_space_leader, 10_000)

      state = base_state()
      shell_state = Runtime.state(state.shell_runtime)
      {generation, shell_state} = TraditionalState.begin_space_leader(shell_state, nil)
      shell_state = TraditionalState.install_space_leader_timer(shell_state, generation, timer)
      state = install_shell_state(state, shell_state)

      assert TraditionalState.space_leader_pending?(Runtime.state(state.shell_runtime))
      assert {:handled, new_state} = Interrupt.handle_key(state, @ctrl_g, 0)
      shell_state = Runtime.state(new_state.shell_runtime)
      refute TraditionalState.space_leader_pending?(shell_state)
      assert TraditionalState.space_leader_timer(shell_state) == nil
      assert Process.read_timer(timer) == false
    end
  end

  describe "mode reset" do
    test "resets :insert to :normal" do
      state = base_state()
      vim = %{state.workspace.editing | mode: :insert, mode_state: Mode.initial_state()}
      state = %{state | workspace: %{state.workspace | editing: vim}}

      assert {:handled, new_state} = Interrupt.handle_key(state, @ctrl_g, 0)
      assert new_state.workspace.editing.mode == :normal
    end

    test "resets :visual to :normal" do
      state = base_state()
      vim = %{state.workspace.editing | mode: :visual, mode_state: Mode.initial_state()}
      state = %{state | workspace: %{state.workspace | editing: vim}}

      assert {:handled, new_state} = Interrupt.handle_key(state, @ctrl_g, 0)
      assert new_state.workspace.editing.mode == :normal
    end

    test "resets :operator_pending to :normal" do
      state = base_state()
      vim = %{state.workspace.editing | mode: :operator_pending, mode_state: Mode.initial_state()}
      state = %{state | workspace: %{state.workspace | editing: vim}}

      assert {:handled, new_state} = Interrupt.handle_key(state, @ctrl_g, 0)
      assert new_state.workspace.editing.mode == :normal
    end

    test "resets :command to :normal" do
      state = base_state()
      vim = %{state.workspace.editing | mode: :command, mode_state: Mode.initial_state()}
      state = %{state | workspace: %{state.workspace | editing: vim}}

      assert {:handled, new_state} = Interrupt.handle_key(state, @ctrl_g, 0)
      assert new_state.workspace.editing.mode == :normal
    end

    test "fresh mode_state replaces stale non-normal mode state" do
      state = base_state()

      vim = %{
        state.workspace.editing
        | mode: :normal,
          mode_state: Minga.Mode.CommandState.new("w")
      }

      state = %{state | workspace: %{state.workspace | editing: vim}}

      assert {:handled, new_state} = Interrupt.handle_key(state, @ctrl_g, 0)
      assert new_state.workspace.editing.mode == :normal
      assert new_state.workspace.editing.mode_state == Mode.initial_state()
    end

    test "fresh mode_state clears leader sequence state" do
      state = base_state()

      mode_state = %{
        Mode.initial_state()
        | leader_node: %{?b => {:command, :list_buffers}},
          leader_keys: ["SPC"],
          prefix_node: %{?g => {:command, :goto_line}},
          prefix_keys: ["g"],
          insert_changed: true
      }

      vim = %{state.workspace.editing | mode_state: mode_state}
      state = %{state | workspace: %{state.workspace | editing: vim}}

      assert {:handled, new_state} = Interrupt.handle_key(state, @ctrl_g, 0)
      assert new_state.workspace.editing.mode_state == Mode.initial_state()
    end

    test "leaves :normal mode unchanged" do
      state = base_state()
      assert state.workspace.editing.mode == :normal
      assert {:handled, new_state} = Interrupt.handle_key(state, @ctrl_g, 0)
      assert new_state.workspace.editing.mode == :normal
    end

    test "resets active register and change recorder on non-normal interrupt" do
      state = base_state()
      vim = state.workspace.editing
      reg = MingaEditor.State.Registers.set_active(vim.reg, "a")
      rec = MingaEditor.ChangeRecorder.start_recording(vim.change_recorder)

      dirty_vim =
        vim
        |> VimState.transition(:operator_pending, %Minga.Mode.OperatorPendingState{
          operator: :delete
        })
        |> VimState.set_registers(reg)
        |> VimState.set_change_recorder(rec)

      state = %{state | workspace: SessionState.set_editing(state.workspace, dirty_vim)}

      assert {:handled, new_state} = Interrupt.handle_key(state, @ctrl_g, 0)
      assert new_state.workspace.editing.mode == :normal
      assert new_state.workspace.editing.mode_state == Mode.initial_state()
      assert new_state.workspace.editing.reg.active == ""
      assert new_state.workspace.editing.change_recorder.phase == :idle
      assert new_state.workspace.editing.change_recorder.pending_keys == []
    end
  end

  describe "overlay dismissal" do
    test "cancels a picker without resetting the underlying Insert mode" do
      state = base_state()
      workspace = SessionState.transition_mode(state.workspace, :insert)
      state = open_modal_variant(%{state | workspace: workspace}, :picker)

      assert {:handled, new_state} = Interrupt.handle_key(state, @ctrl_g, 0)
      assert Runtime.state(new_state.shell_runtime).modal == :none
      assert new_state.workspace.editing == workspace.editing
    end

    test "Ctrl-G after live picker preview restores both the original file and prior Vim state" do
      preview = start_supervised!({Minga.Buffer.Process, content: "preview"})

      state = base_state() |> with_active_buffer_window()
      origin_buf = state.workspace.buffers.active
      restore = MingaEditor.UI.Picker.Source.capture_origin(state)

      buffers_with_preview = MingaEditor.State.Buffers.add(state.workspace.buffers, preview)
      preview_buffers = MingaEditor.State.Buffers.switch_to_pid(buffers_with_preview, preview)
      visual_state = %Minga.Mode.VisualState{visual_type: :char, visual_anchor: {0, 1}}

      preview_workspace =
        state.workspace
        |> SessionState.activate_buffer(preview_buffers)
        |> SessionState.transition_mode(:visual, visual_state)

      picker =
        MingaEditor.UI.Picker.new([
          %MingaEditor.UI.Picker.Item{id: "p", label: "p"}
        ])

      picker_state = %Picker{
        picker: picker,
        source: MingaEditor.UI.Picker.BufferSource,
        restore: restore
      }

      state =
        %{state | workspace: preview_workspace}
        |> ModalWorkflow.open({:picker, PickerPayload.new(picker_state)})

      assert {:handled, canceled} = Interrupt.handle_key(state, @ctrl_g, 0)
      assert Runtime.state(canceled.shell_runtime).modal == :none
      assert canceled.workspace.buffers.active == origin_buf
      assert canceled.workspace.editing.mode == :visual
      assert canceled.workspace.editing.mode_state == visual_state
    end

    test "dismisses which-key popup" do
      state = WhichKeyWorkflow.begin(base_state(), %{}, [])
      state = WhichKeyWorkflow.reveal(state, state.shell_runtime.state.whichkey.generation)

      assert {:handled, new_state} = Interrupt.handle_key(state, @ctrl_g, 0)
      assert Runtime.state(new_state.shell_runtime).whichkey.node == nil
      assert Runtime.state(new_state.shell_runtime).whichkey.show == false
    end

    test "preserves conflict prompt instead of dismissing it" do
      state = base_state()
      buf = state.workspace.buffers.active
      state = ModalWorkflow.open(state, {:conflict, ConflictPayload.new(buf, "/tmp/test.txt")})

      assert {:handled, ^state} = Interrupt.handle_key(state, @ctrl_g, 0)
      assert ModalOverlay.match(Runtime.state(state.shell_runtime).modal, :conflict)
    end

    test "closes completion menu" do
      state = %{
        base_state()
        | workspace: SessionState.transition_mode(base_state().workspace, :insert)
      }

      completion = %Completion{items: [], trigger_position: {0, 0}}

      payload =
        MingaEditor.State.ModalOverlay.Completion.new(1, completion: completion)

      state = ModalWorkflow.open(state, {:completion, payload})

      assert {:handled, new_state} = Interrupt.handle_key(state, @ctrl_g, 0)
      assert MingaEditor.Shell.Traditional.ModalWorkflow.completion(new_state) == nil
      refute ModalOverlay.match(new_state.shell_runtime.state.modal, :completion)
    end

    test "clears the notice without mutating operation feedback" do
      state =
        base_state()
        |> MingaEditor.Shell.Traditional.NoticeWorkflow.publish("some message")

      {operation_feedback, _operation} =
        OperationFeedback.start(
          state.feedback.operation_feedback,
          :external_format,
          "buffer:ctrl-g",
          "Formatting"
        )

      state = %{
        state
        | feedback: Feedback.accept_operation_feedback(state.feedback, operation_feedback)
      }

      operation_feedback = state.feedback.operation_feedback

      assert {:handled, new_state} = Interrupt.handle_key(state, @ctrl_g, 0)
      assert new_state.shell_runtime.state.notice.message == nil
      assert new_state.feedback.operation_feedback == operation_feedback
    end
  end

  describe "combined resets" do
    for variant <- [:prompt, :completion] do
      test "resets stale axes while dismissing #{variant} modal" do
        variant = unquote(variant)

        {state, hover} =
          base_state()
          |> open_modal_variant(variant)
          |> dirty_interrupt_axes()

        assert {:handled, new_state} = Interrupt.handle_key(state, @ctrl_g, 0)
        assert_known_good_after_interrupt(new_state, hover)
      end
    end

    test "conflict modal freezes editor axes and preserves conflict on Ctrl-G" do
      {state, _hover} =
        base_state()
        |> open_modal_variant(:conflict)
        |> dirty_interrupt_axes()

      assert {:handled, ^state} = Interrupt.handle_key(state, @ctrl_g, 0)
      assert ModalOverlay.match(Runtime.state(state.shell_runtime).modal, :conflict)
    end
  end

  describe "handler ordering" do
    test "ConflictPrompt precedes Interrupt in overlay_handlers" do
      [first, second | _] = Input.overlay_handlers()
      assert first == MingaEditor.Input.ConflictPrompt
      assert second == Interrupt
    end
  end

  describe "retired buffer conflict cleanup" do
    test "retiring a conflict's owning buffer clears only that conflict and keeps unrelated conflicts active" do
      base = base_state()
      buf_a = base.workspace.buffers.active
      buf_b = start_supervised!({BufferProcess, content: "other"}, id: {:conflict_b, make_ref()})

      buffers = Buffers.add_background(base.workspace.buffers, buf_b)
      state = %{base | workspace: SessionState.set_buffers(base.workspace, buffers)}

      # Retiring buf_a clears buf_a's conflict
      conflict_a =
        state
        |> ModalWorkflow.open({:conflict, ConflictPayload.new(buf_a, "/tmp/a.txt")})
        |> MingaEditor.Shell.Traditional.NoticeWorkflow.publish("a.txt changed on disk")

      retired_a = EditorState.remove_buffer(conflict_a, buf_a)
      assert retired_a.shell_runtime.state.modal == :none
      assert retired_a.shell_runtime.state.notice.message == nil

      # Retiring buf_a leaves an unrelated conflict on buf_b intact
      conflict_b =
        ModalWorkflow.open(state, {:conflict, ConflictPayload.new(buf_b, "/tmp/b.txt")})

      retired_other = EditorState.remove_buffer(conflict_b, buf_a)
      assert {:conflict, %{buffer: ^buf_b}} = retired_other.shell_runtime.state.modal

      # Even if a buffer exits directly before remove_buffer runs, ConflictPrompt and Interrupt
      # dismiss the dead buffer's conflict cleanly instead of trapping Escape/Ctrl-G or crashing
      {:ok, doomed_buf} = BufferProcess.start_link(content: "doomed")

      dead_conflict =
        ModalWorkflow.open(state, {:conflict, ConflictPayload.new(doomed_buf, "/tmp/doomed.txt")})

      :ok = GenServer.stop(doomed_buf)

      assert {:passthrough, after_key} =
               MingaEditor.Input.ConflictPrompt.handle_key(dead_conflict, ?r, 0)

      assert after_key.shell_runtime.state.modal == :none

      assert {:handled, after_ctrl_g} = Interrupt.handle_key(dead_conflict, @ctrl_g, 0)
      assert after_ctrl_g.shell_runtime.state.modal == :none
    end
  end
end
