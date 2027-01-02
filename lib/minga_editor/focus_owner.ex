defmodule MingaEditor.FocusOwner do
  @moduledoc "Derives keyboard ownership for semantic presentation and input admission."

  alias Minga.RenderModel.UI.FocusOwner
  alias MingaEditor.Extension.{NativeFocus, Sidebar}
  alias MingaEditor.Input.AgentHelp
  alias MingaEditor.Input.EmptyState
  alias MingaEditor.Input.InlineAsk
  alias MingaEditor.Input.InlineEdit
  alias MingaEditor.Input.InlineOverlay
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.ModalOverlay
  alias MingaEditor.State.ModalOverlay.Conflict
  alias MingaEditor.State.Search

  @typedoc "Exclusive modal currently owning keyboard and GUI action admission, or `:none`."
  @type exclusive_modal ::
          :conflict
          | :new_project
          | :onboarding
          | :act_menu
          | :picker
          | :quit_prompt
          | :prompt
          | :mode_prompt
          | :none

  @spec exclusive_modal(EditorState.t()) :: exclusive_modal()
  def exclusive_modal(%EditorState{} = state) do
    shell_state = Runtime.state(state.shell_runtime)
    modal = modal(shell_state)

    case active_exclusive_modal(ModalOverlay.tag(modal), modal, state) do
      {kind, _owner} -> kind
      :none -> :none
    end
  end

  @spec derive(EditorState.t()) :: FocusOwner.t()
  def derive(%EditorState{} = state) do
    shell_state = Runtime.state(state.shell_runtime)
    modal = modal(shell_state)

    {responder, surface, generation} =
      case active_exclusive_modal(ModalOverlay.tag(modal), modal, state) do
        {_kind, owner} -> owner
        :none -> non_exclusive_owner(ModalOverlay.tag(modal), modal, state)
      end

    %FocusOwner{
      responder: responder,
      surface: surface,
      window_id: state.workspace.windows.active,
      generation: generation
    }
  end

  @doc "Whether ordinary committed text belongs to the desktop document, including a selected range."
  @spec cua_document_input?(EditorState.t() | map()) :: boolean()
  def cua_document_input?(state),
    do: Minga.Editing.active_model(state) == Minga.Editing.Model.CUA and document_keyboard?(state)

  @doc "Whether the source document owns keyboard input rather than a prompt, leader sequence or overlay."
  @spec document_keyboard?(EditorState.t() | map()) :: boolean()
  def document_keyboard?(
        %EditorState{
          shell_runtime: %{state: %ShellState{whichkey: %{node: nil}}},
          workspace: %{keymap_scope: :editor}
        } = state
      ),
      do: editing_surface(state) == :editor and buffer_edit_target(state) == :document

  def document_keyboard?(_state), do: false

  @doc "The buffer that a locally focused editing command may affect, if any."
  @spec buffer_edit_target(EditorState.t()) :: :document | :composer | :none
  def buffer_edit_target(%EditorState{} = state) do
    # Help covers the keyboard without changing the underlying wire focus
    # surface, just as a local minibuffer can retain the editor's responder.
    if AgentHelp.active?(state) or Minga.Editing.prompt_mode?(state) or
         Minga.Editing.in_leader?(state) do
      :none
    else
      buffer_owner(editing_surface(state), state)
    end
  end

  # Native return restores document text ownership without changing the
  # legacy rail selection that identifies the displayed content.
  @spec editing_surface(EditorState.t()) :: atom()
  defp editing_surface(state) do
    surface = derive(state).surface

    if surface == :sessions_sidebar and NativeFocus.returned_to_document?(state) and
         user_sidebar?(Sidebar.active_in_editor(state)),
       do: :editor,
       else: surface
  end

  # Unclaimed native Edit menu actions and editing-model fallback chords must
  # never turn a read-only chrome surface into an edit of its backing file.
  @doc "Admits local buffer editing commands from the editing-model key fallback."
  @spec admits_buffer_edit_command?(EditorState.t(), term()) :: boolean()
  def admits_buffer_edit_command?(state, command)
      when command in [
             :undo,
             :redo,
             :select_all,
             :paste_after,
             :paste_before,
             :cmd_cut,
             :cmd_copy,
             :delete_visual_selection,
             :yank_visual_selection
           ],
      do: buffer_edit_target(state) != :none

  def admits_buffer_edit_command?(state, command)
      when command in [:keep_minga_change, :reject_minga_change],
      do: buffer_edit_target(state) == :document

  def admits_buffer_edit_command?(state, {command, _count})
      when command in [:keep_minga_change, :reject_minga_change],
      do: buffer_edit_target(state) == :document

  def admits_buffer_edit_command?(state, {command, _count})
      when command in [:paste_after, :paste_before],
      do: buffer_edit_target(state) != :none

  def admits_buffer_edit_command?(_state, _command), do: true

  defp buffer_owner(:agent, %{workspace: %{keymap_scope: :agent, agent_ui: %{panel: panel}}})
       when panel.input_focused,
       do: :composer

  # A side-panel composer may own text even in editor scope. A previously
  # visited conversation's draft cannot own a separately focused file pane.
  defp buffer_owner(:editor, %{
         last_conversation: nil,
         workspace: %{keymap_scope: :editor, agent_ui: %{panel: panel}}
       })
       when panel.visible and panel.input_focused,
       do: :composer

  # Insert completion is attached to the document, unlike command completion.
  defp buffer_owner(surface, %{workspace: workspace} = state)
       when surface in [:editor, :completion] and
              workspace.keymap_scope in [:editor, :task_review, :result_list] do
    case SessionState.active_window_struct(workspace) do
      %{content: {:buffer, buffer}} when buffer == workspace.buffers.active ->
        document_owner(state)

      _other ->
        :none
    end
  end

  defp buffer_owner(_surface, _state), do: :none

  @spec document_owner(EditorState.t()) :: :document | :none
  defp document_owner(state) do
    case Sidebar.active_in_editor(state) do
      %{focused?: true} = entry ->
        if user_sidebar?(entry) and NativeFocus.returned_to_document?(state),
          do: :document,
          else: :none

      _unfocused ->
        :document
    end
  end

  defp user_sidebar?(%{source: :config}), do: true
  defp user_sidebar?(%{source: {:extension, _}}), do: true
  defp user_sidebar?(_entry), do: false

  defp modal(%ShellState{modal: modal}), do: modal
  defp modal(_shell_state), do: :none

  # Single precedence ladder shared by derive/1 and exclusive_modal/1 so focus
  # ownership and GUI action admission cannot drift apart.
  # Precedence: conflict -> new_project -> onboarding -> act_menu -> picker -> quit_prompt -> prompt -> mode_prompt.
  @spec active_exclusive_modal(:none | ModalOverlay.variant(), ModalOverlay.t(), EditorState.t()) ::
          {exclusive_modal(), {FocusOwner.responder(), FocusOwner.surface(), non_neg_integer()}}
          | :none
  defp active_exclusive_modal(:conflict, {:conflict, %Conflict{generation: generation}}, _state),
    do: {:conflict, {:editor_view, :conflict, generation}}

  defp active_exclusive_modal(:new_project, {:new_project, _payload}, _state),
    do: {:new_project, {:editor_view, :prompt, 0}}

  defp active_exclusive_modal(:onboarding, {:onboarding, _payload}, _state),
    do: {:onboarding, {:editor_view, :prompt, 0}}

  # An explicit ActMenu opened via C-. sits below conflict, new_project, and
  # onboarding, and above picker, pending_quit, prompt, completions, search, and inline fields.
  defp active_exclusive_modal(
         _tag,
         _modal,
         %{
           session: %{pending_quit: nil},
           shell_runtime: %Runtime{state: %ShellState{act_menu: menu}}
         }
       )
       when menu != nil,
       do: {:act_menu, {:editor_view, :act_menu, 0}}

  # Picker precedes pending_quit, prompt, and inline overlays per FocusPriorityLaws.
  defp active_exclusive_modal(:picker, {:picker, %{picker_ui: picker}}, _state) do
    responder =
      if MingaEditor.State.Picker.list_keys?(picker), do: :editor_view, else: :picker_query

    {:picker, {responder, :picker, picker.activation_offer.generation}}
  end

  # The quit confirmation reserves prompt input ahead of prompt overlays and inline fields.
  defp active_exclusive_modal(_tag, _modal, %{
         session: %{pending_quit: %MingaEditor.State.QuitPrompt{generation: generation}}
       }),
       do: {:quit_prompt, {:editor_view, :prompt, generation}}

  defp active_exclusive_modal(
         :prompt,
         {:prompt, %{prompt_ui: %{generation: generation}}},
         _state
       ),
       do: {:prompt, {:editor_view, :prompt, generation}}

  # Command completion is handled by the editing model's command-mode handler
  # and retains prompt-level priority over inline overlays.
  defp active_exclusive_modal(
         :command_completion,
         {:command_completion, %{generation: generation}},
         %{workspace: %{editing: %{mode: :command}}}
       ),
       do: {:mode_prompt, {:editor_view, :command_completion, generation}}

  defp active_exclusive_modal(tag, _modal, %{workspace: %{editing: %{mode: mode}}})
       when tag in [:none, :completion, :command_completion] and
              mode in [
                :command,
                :eval,
                :search_prompt,
                :delete_confirm,
                :substitute_confirm,
                :extension_confirm,
                :tool_confirm
              ],
       do: {:mode_prompt, {:editor_view, :prompt, 0}}

  defp active_exclusive_modal(tag, _modal, _state)
       when tag in [:none, :completion, :command_completion],
       do: :none

  defp non_exclusive_owner(:completion, {:completion, %{completion: completion}}, state) do
    if Minga.Editing.Completion.has_candidates?(completion) and Minga.Editing.inserting?(state) do
      {:editor_view, :completion, ModalWorkflow.completion_generation(state)}
    else
      search_or_inline_owner(state)
    end
  end

  defp non_exclusive_owner(tag, _modal, state)
       when tag in [:none, :command_completion],
       do: search_or_inline_owner(state)

  defp search_or_inline_owner(%{workspace: %{editing: %{mode: :search}}} = state) do
    if Search.gui_search_active?(state.workspace.search) do
      {:search_query, :search, 0}
    else
      {:editor_view, :search, 0}
    end
  end

  defp search_or_inline_owner(state), do: inline_owner(active_inline(state), state)

  defp active_inline(%{shell_runtime: %{state: %ShellState{}}} = state) do
    {InlineOverlay.active(state, InlineEdit.spec()),
     InlineOverlay.active(state, InlineAsk.spec([]))}
  end

  defp active_inline(_state), do: {nil, nil}

  defp inline_owner({%MingaEditor.State.InlineEdit{}, _ask}, _state),
    do: {:inline_edit, :inline_edit, 0}

  defp inline_owner({nil, %MingaEditor.State.InlineAsk{}}, _state),
    do: {:editor_view, :inline_ask, 0}

  defp inline_owner({nil, nil}, state), do: lower_owner(state)

  defp lower_owner(state) do
    if Search.gui_search_active?(state.workspace.search) do
      {:search_query, :search, 0}
    else
      hover_owner(Runtime.state(state.shell_runtime), state)
    end
  end

  # Hover is an overlay handler above surface routing, but below the modals.
  defp hover_owner(%ShellState{hover_popup: %{focused: true}}, _state),
    do: {:editor_view, :hover_popup, 0}

  defp hover_owner(%ShellState{} = shell, state) do
    drawers = ShellState.drawers(shell)
    kind = Drawers.top(drawers)

    cond do
      ShellState.sessions_sidebar_focused?(shell) ->
        if Minga.Editing.in_leader?(state) and state.workspace.editing.mode == :normal,
          do: {:editor_view, :editor, 0},
          else: {:editor_view, :sessions_sidebar, 0}

      kind in [:tasks, :diagnostics, :quickfix, :install_output, :output] or
          match?({:snapshot, _}, kind) ->
        if Drawers.focused?(drawers, kind) and
             (kind != :diagnostics or MingaEditor.Layout.GUI.diagnostics_available?(state)),
           do: drawer_owner(state, kind),
           else: surface_owner(state)

      true ->
        surface_owner(state)
    end
  end

  defp hover_owner(_shell, state), do: surface_owner(state)

  # Native leader replay stops if the logical responder changes between SPC
  # and the next key. These handlers yield the sequence without moving focus.
  defp drawer_owner(_state, :tasks), do: {:editor_view, :tasks, 0}

  defp drawer_owner(%{workspace: %{editing: %{mode: :normal}}}, {:snapshot, _}),
    do: {:editor_view, :snapshot_drawer, 0}

  defp drawer_owner(%{workspace: %{editing: %{mode: :normal}}} = state, kind) do
    if Minga.Editing.in_leader?(state),
      do: {:editor_view, :editor, 0},
      else: {:editor_view, drawer_surface(kind), 0}
  end

  defp drawer_owner(state, kind) do
    if Minga.Editing.prompt_mode?(state),
      do: {:editor_view, :editor, 0},
      else: {:editor_view, drawer_surface(kind), 0}
  end

  defp drawer_surface({:snapshot, _module}), do: :snapshot_drawer
  defp drawer_surface(kind), do: kind

  defp surface_owner(%{workspace: %{keymap_scope: :file_tree, file_tree: ft}} = state) do
    case MingaEditor.State.FileTree.editing(ft) do
      %{token: token} -> {:inline_edit, :inline_edit, token}
      nil -> normal_source_owner(state)
    end
  end

  defp surface_owner(state), do: normal_source_owner(state)

  # EmptyState and GitStatus yield leader input to ModeFSM; FileTree browse
  # delegates it there. Native editing/help/filter admission happens first.
  defp normal_source_owner(%{workspace: %{editing: %{mode: :normal}}} = state) do
    if Minga.Editing.in_leader?(state) and yields_to_leader?(state) do
      {:editor_view, :editor, 0}
    else
      scope_owner(state)
    end
  end

  defp normal_source_owner(state), do: scope_owner(state)

  defp yields_to_leader?(%{
         workspace: %{keymap_scope: :file_tree, file_tree: %{interaction: :browse}}
       }),
       do: true

  defp yields_to_leader?(%{workspace: %{keymap_scope: scope}})
       when scope in [:editor, :queue, :task_review],
       do: true

  # Agent chat and the file viewer yield every leader key to ModeFSM; a focused
  # composer stays agent-owned. Hover runs above this layer.
  defp yields_to_leader?(%{
         workspace: %{keymap_scope: :agent, agent_ui: %{panel: %{input_focused: false}}}
       }),
       do: true

  defp yields_to_leader?(_state), do: false

  defp scope_owner(%{workspace: %{keymap_scope: :editor}} = state) do
    surface =
      case Sidebar.active_in_editor(state) do
        %{focused?: true, source: source} when source != :builtin -> :sessions_sidebar
        _other -> if EmptyState.showing_home?(state), do: :empty_state, else: :editor
      end

    {:editor_view, surface, 0}
  end

  defp scope_owner(state), do: {:editor_view, scope_surface(state.workspace.keymap_scope), 0}

  defp scope_surface(:file_tree), do: :file_tree
  defp scope_surface(:agent), do: :agent
  defp scope_surface(:subagent_peek), do: :agent
  defp scope_surface(:queue), do: :queue
  defp scope_surface(scope) when scope in [:editor, :task_review, :result_list], do: :editor
end
