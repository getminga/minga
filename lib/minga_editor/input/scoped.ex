defmodule MingaEditor.Input.Scoped do
  @moduledoc """
  Scope-aware input handler for the active surface handler list.

  Runs after modal overlay handlers and before the mode FSM fallback. Resolves
  keys through the active keymap scope, handling scope-specific bindings,
  prefix sequences, and sub-state dispatch (search input, mention completion).

  For the `:editor` scope, keys pass through to the mode FSM unless the agent
  side panel is visible, in which case panel-specific handling applies.

  For the `:agent` scope, keys are resolved against the agent scope trie.
  Context-dependent sub-states (mention completion, tool approval) are
  handled before trie lookup; Diff Review keys come from the trie through
  the keymap context. The leader key
  (SPC) always passes through to the mode FSM for which-key integration.

  For the `:file_tree` scope, tree-specific keys are handled via scope
  resolution and unmatched keys delegate to the mode FSM with the tree
  buffer swapped in as the active buffer (providing full vim navigation).
  """

  @behaviour MingaEditor.Input.Handler

  @type state :: MingaEditor.Input.Handler.handler_state()

  import Bitwise

  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.UIState.Panel
  alias MingaEditor.Commands
  alias MingaEditor.Commands.Agent, as: AgentCommands
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.Input.AgentPanel
  alias MingaEditor.Commands.AgentSubStates
  alias MingaEditor.Shell.Traditional.Workflow, as: TraditionalWorkflow
  alias Minga.Keymap

  alias Minga.Keymap.Scope

  @ctrl MingaEditor.Input.mod_ctrl()
  @alt MingaEditor.Input.mod_alt()
  @cmd 0x08
  @tab 9
  @space 32
  @native_stop {?., @cmd}
  @cua_stop Minga.Keymap.Scope.Agent.cua_stop_key()

  @doc "Names Stop only when the focused native surface routes its stop chord to it."
  @spec agent_stop_key_hint(EditorState.t(), Minga.RenderModel.UI.FocusOwner.t()) ::
          String.t() | nil
  def agent_stop_key_hint(
        %{frontend: %{capabilities: %{platform: :macos}}, workspace: %{keymap_scope: :agent}} =
          state,
        %{surface: :agent, responder: :editor_view}
      ) do
    if agent_shortcut(state, @native_stop) == {:command, :agent_abort},
      do: Minga.Keymap.Defaults.platform_key(:agent_abort)
  end

  def agent_stop_key_hint(
        %{frontend: %{capabilities: %{platform: :macos}}, workspace: %{keymap_scope: :editor}} =
          state,
        %{surface: :editor, responder: :editor_view}
      ) do
    cua? = cua_active?(state)
    binding_state = if cua?, do: :cua, else: :normal

    if cua? or not Minga.Editing.owns_next_key?(state) do
      case Keymap.resolve_scoped_key(:editor, binding_state, @native_stop,
             keymap_server: state.interaction.keymap_server
           ) do
        {:command, :agent_abort} -> Minga.Keymap.Defaults.platform_key(:agent_abort)
        _not_routed -> nil
      end
    end
  end

  def agent_stop_key_hint(
        %{frontend: %{capabilities: %{platform: :gtk4}}, workspace: %{keymap_scope: :agent}} =
          state,
        %{surface: :agent, responder: :editor_view}
      ) do
    if cua_active?(state) and agent_shortcut(state, @cua_stop) == {:command, :agent_abort},
      do: Minga.Keymap.Scope.Agent.cua_stop_hint()
  end

  def agent_stop_key_hint(
        %{frontend: %{capabilities: %{platform: :gtk4}}, workspace: %{keymap_scope: :editor}} =
          state,
        %{surface: :editor, responder: :editor_view}
      ) do
    if cua_active?(state) do
      case Keymap.resolve_scoped_key(:editor, :cua, @cua_stop,
             keymap_server: state.interaction.keymap_server
           ) do
        {:command, :agent_abort} -> Minga.Keymap.Scope.Agent.cua_stop_hint()
        _not_routed -> nil
      end
    end
  end

  def agent_stop_key_hint(_state, _owner), do: nil

  @spec agent_shortcut(EditorState.t(), {non_neg_integer(), non_neg_integer()}) ::
          {:command, atom()} | {:prefix, Keymap.Bindings.node_t()} | :not_found
  defp agent_shortcut(state, key) do
    if agent_passthrough?(state, key) do
      :not_found
    else
      case agent_binding_state(state) do
        :input_normal -> AgentPanel.composer_normal_binding(state, key)
        binding_state -> agent_scope_binding(state, binding_state, key)
      end
    end
  end

  @spec agent_scope_binding(
          EditorState.t(),
          Scope.vim_state(),
          {non_neg_integer(), non_neg_integer()}
        ) ::
          {:command, atom()} | {:prefix, Keymap.Bindings.node_t()} | :not_found
  defp agent_scope_binding(state, vim_state, key) do
    case pending_agent_binding(state, key) do
      :not_found ->
        resolve_agent_binding(state, vim_state, key)

      bound ->
        bound
    end
  end

  @spec resolve_agent_binding(EditorState.t(), Scope.vim_state(), Keymap.Bindings.key()) ::
          {:command, atom()} | {:prefix, Keymap.Bindings.node_t()} | :not_found
  defp resolve_agent_binding(state, vim_state, key) do
    context = AgentPanel.keymap_context(state)

    case Keymap.resolve_scoped_key(:agent, vim_state, key, context) do
      :not_found when key == {??, 0} ->
        if cua_transcript_help?(state, context),
          do: {:command, :agent_toggle_help},
          else: :not_found

      result ->
        result
    end
  end

  @spec cua_transcript_help?(EditorState.t(), Scope.context()) :: boolean()
  defp cua_transcript_help?(state, context) do
    cua_active?(state) and not state.workspace.agent_ui.panel.input_focused and
      not Keyword.get(context, :disconnected_chat, false)
  end

  @spec pending_agent_binding(EditorState.t(), {non_neg_integer(), non_neg_integer()}) ::
          {:command, atom()} | {:prefix, Keymap.Bindings.node_t()} | :not_found
  defp pending_agent_binding(state, key) do
    case UIState.pending_prefix(state.workspace.agent_ui) do
      nil -> :not_found
      prefix -> Keymap.Bindings.lookup(prefix, key)
    end
  end

  # ── Handler callback ───────────────────────────────────────────────────────

  @impl true
  @spec handle_key(state(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()

  # ── Editor scope ─────────────────────────────────────────────────────────

  # Editor scope with agent side panel: handled by Input.AgentPanel.
  # Editor scope without panel: in CUA mode, resolve through the editor
  # scope trie for Ctrl fallbacks (undo, redo, paste, etc.) before
  # CUA.Dispatch eats the key. In vim mode, a ⌘ chord resolves through the
  # editor scope's macOS platform aliases (⌘. stops Minga); every other key
  # passes through to the Mode FSM, which gives ⌘ no meaning.
  def handle_key(%{workspace: %{keymap_scope: :editor}} = state, cp, mods) do
    case editor_binding_state(state, {cp, mods}) do
      nil -> {:passthrough, state}
      binding_state -> resolve_editor_key(state, binding_state, {cp, mods})
    end
  end

  # ── Agent scope ──────────────────────────────────────────────────────────

  # Agent scope: dispatch through scope resolution.
  # Matches when in agent scope (window-level agent
  # chat split pane or full agent view).
  def handle_key(%{workspace: %{keymap_scope: :agent}} = state, cp, mods) do
    handle_agent_key(state, cp, mods)
  end

  # File tree scope: handled by Input.FileTreeHandler.

  # Unknown scope: passthrough
  def handle_key(state, _cp, _mods), do: {:passthrough, state}

  @spec editor_binding_state(EditorState.t(), Keymap.Bindings.key()) :: :cua | :normal | nil
  defp editor_binding_state(state, {cp, mods}) do
    cond do
      cua_active?(state) -> :cua
      Minga.Editing.owns_next_key?(state) -> nil
      band(mods, @cmd) != 0 or (band(mods, @ctrl) != 0 and cp in [13, 127]) -> :normal
      true -> nil
    end
  end

  @doc "Returns candidate scope chords for the current editor, using the same scope layers as input."
  @spec command_chords(EditorState.t()) :: [[Keymap.Bindings.key()]]
  def command_chords(%{workspace: %{keymap_scope: :editor}} = state) do
    mode = if cua_active?(state), do: :cua, else: :normal
    context = [keymap_server: state.interaction.keymap_server]
    chord_paths(Scope.keymap_node(:editor, mode, context))
  end

  def command_chords(%{workspace: %{keymap_scope: :agent}} = state) do
    context = AgentPanel.keymap_context(state)
    chords = chord_paths(Scope.keymap_node(:agent, agent_binding_state(state), context))
    if cua_transcript_help?(state, context), do: [[{??, 0}] | chords], else: chords
  end

  def command_chords(_state), do: []

  @doc "Resolves a potential first key through the same pure scope lookup as dispatch."
  @spec command_route(EditorState.t(), Keymap.Bindings.key()) :: Scope.resolve_result() | :blocked
  def command_route(%{workspace: %{keymap_scope: :editor}} = state, key) do
    case editor_binding_state(state, key) do
      nil ->
        :not_found

      mode ->
        binding =
          Keymap.resolve_scoped_key(:editor, mode, key,
            keymap_server: state.interaction.keymap_server
          )

        expose_editor_route(state, binding)
    end
  end

  def command_route(%{workspace: %{keymap_scope: :agent}} = state, key) do
    if agent_passthrough?(state, key), do: :not_found, else: agent_shortcut(state, key)
  end

  def command_route(_state, _key), do: :not_found

  @spec expose_editor_route(EditorState.t(), Scope.resolve_result()) ::
          Scope.resolve_result() | :blocked
  defp expose_editor_route(state, {:command, command} = route) do
    if MingaEditor.FocusOwner.admits_buffer_edit_command?(state, command),
      do: route,
      else: :blocked
  end

  defp expose_editor_route(_state, {:prefix, _node}), do: :blocked
  defp expose_editor_route(_state, :not_found), do: :not_found

  @spec chord_paths(Keymap.Bindings.node_t()) :: [[Keymap.Bindings.key()]]
  defp chord_paths(node), do: Enum.map(Keymap.Bindings.commands(node), &elem(&1, 0))

  @spec agent_binding_state(EditorState.t()) :: Scope.vim_state()
  defp agent_binding_state(state) do
    cond do
      cua_active?(state) -> :cua
      not state.workspace.agent_ui.panel.input_focused -> :normal
      Minga.Editing.inserting?(state) -> :insert
      true -> :input_normal
    end
  end

  @spec agent_passthrough?(EditorState.t(), Keymap.Bindings.key()) :: boolean()
  defp agent_passthrough?(state, {cp, mods}) do
    not state.workspace.agent_ui.panel.input_focused and
      ((cp == @space and band(mods, @ctrl) == 0) or Minga.Editing.owns_next_key?(state))
  end

  # ══════════════════════════════════════════════════════════════════════════
  # Agent scope dispatch
  # ══════════════════════════════════════════════════════════════════════════

  @spec handle_agent_key(EditorState.t(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()

  # Dismiss toast on any key (then re-process)
  defp handle_agent_key(state, cp, mods) do
    if state.workspace.agent_ui.toast != nil do
      state =
        TraditionalWorkflow.install_agent_ui(
          state,
          UIState.dismiss_toast(state.workspace.agent_ui)
        )

      handle_agent_key(state, cp, mods)
    else
      do_handle_agent_key(state, cp, mods)
    end
  end

  defp do_handle_agent_key(state, cp, mods) do
    if agent_passthrough?(state, {cp, mods}),
      do: {:passthrough, state},
      else: dispatch_agent_key_inner(state, cp, mods)
  end

  defp dispatch_agent_key_inner(state, cp, mods) do
    panel = state.workspace.agent_ui.panel

    # Sub-state handlers (mention, approval) are separate Input.Handler modules
    # in the surface handler list. They run before Scoped. Diff Review keys are
    # scope bindings derived from the keymap context.

    # CUA mode: resolve all keys through the :cua trie. No vim modes.
    if cua_active?(state) do
      resolve_agent_key(state, :cua, cp, mods)
    else
      dispatch_agent_key_vim(state, panel, cp, mods)
    end
  end

  # Vim-mode agent key dispatch. Split out so CUA path stays clean.
  @spec dispatch_agent_key_vim(EditorState.t(), Panel.t(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  defp dispatch_agent_key_vim(state, %Panel{input_focused: true}, @tab, 0) do
    case PromptBuffer.toggle_paste_at_cursor(state.workspace.agent_ui) do
      {:handled, ui} ->
        {:handled, TraditionalWorkflow.install_agent_ui(state, ui)}

      :not_applicable ->
        resolve_agent_key(state, Minga.Editing.binding_state(state), @tab, 0)
    end
  end

  defp dispatch_agent_key_vim(state, %Panel{input_focused: true}, cp, mods),
    do: handle_focused_input(state, cp, mods)

  defp dispatch_agent_key_vim(state, %Panel{}, cp, mods),
    do: resolve_agent_key(state, :normal, cp, mods)

  defp handle_focused_input(state, cp, mods) do
    if Minga.Editing.inserting?(state) do
      # In insert mode, fall through to scope trie for self-insert,
      # Enter, Backspace, Ctrl combos, etc.
      resolve_agent_key(state, :insert, cp, mods)
    else
      handle_focused_input_normal(state, cp, mods)
    end
  end

  @spec handle_focused_input_normal(EditorState.t(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  defp handle_focused_input_normal(state, 27, 0) do
    case Minga.Editing.mode(state) do
      :normal -> {:handled, AgentCommands.scope_enter_transcript_nav(state)}
      _ -> {:handled, AgentPanel.dispatch_prompt_via_mode_fsm(state, 27, 0)}
    end
  end

  defp handle_focused_input_normal(state, cp, mods) do
    # Normal, visual and operator-pending keys share the composer dispatch,
    # which runs a failed start's remedy key before Vim editing.
    {:handled, AgentPanel.dispatch_composer_normal_key(state, cp, mods)}
  end

  @spec cua_active?(map()) :: boolean()
  defp cua_active?(state) do
    Minga.Editing.active_model(state) == Minga.Editing.Model.CUA
  end

  # ── Agent scope trie resolution ────────────────────────────────────────────

  @spec resolve_agent_key(
          EditorState.t(),
          Scope.vim_state(),
          non_neg_integer(),
          non_neg_integer()
        ) ::
          MingaEditor.Input.Handler.result()
  defp resolve_agent_key(state, vim_state, cp, mods) do
    key = {cp, mods}

    # Check if we're continuing a prefix sequence
    case UIState.pending_prefix(state.workspace.agent_ui) do
      nil ->
        # Fresh lookup
        resolve_scope_key(state, :agent, vim_state, key, cp, mods)

      %Keymap.Bindings.Node{} = prefix_node ->
        state =
          TraditionalWorkflow.install_agent_ui(
            state,
            UIState.clear_prefix(state.workspace.agent_ui)
          )

        case Keymap.Bindings.lookup(prefix_node, key) do
          {:command, command} ->
            {:handled, Commands.execute(state, command)}

          {:prefix, sub_node} ->
            # Another prefix level (rare)
            {:handled,
             TraditionalWorkflow.install_agent_ui(
               state,
               UIState.set_prefix(state.workspace.agent_ui, sub_node)
             )}

          :not_found ->
            # Invalid prefix continuation, re-process the key normally
            resolve_scope_key(state, :agent, vim_state, key, cp, mods)
        end
    end
  end

  @spec resolve_editor_key(
          EditorState.t(),
          :cua | :normal,
          {non_neg_integer(), non_neg_integer()}
        ) ::
          MingaEditor.Input.Handler.result()
  defp resolve_editor_key(state, vim_state, key) do
    case Keymap.resolve_scoped_key(:editor, vim_state, key,
           keymap_server: state.interaction.keymap_server
         ) do
      {:command, command} ->
        dispatch_editor_command(state, vim_state, command)

      {:prefix, _node} ->
        {:handled, state}

      :not_found ->
        {:passthrough, state}
    end
  end

  @spec dispatch_editor_command(EditorState.t(), :cua | :normal, atom()) ::
          MingaEditor.Input.Handler.result()
  defp dispatch_editor_command(state, vim_state, command) do
    cond do
      MingaEditor.FocusOwner.admits_buffer_edit_command?(state, command) ->
        state = clear_normal_pending(state, vim_state)
        {:handled, Commands.execute(state, command)}

      Minga.Editing.owns_next_key?(state) ->
        {:passthrough, state}

      true ->
        {:handled, state}
    end
  end

  @spec clear_normal_pending(EditorState.t(), :cua | :normal) :: EditorState.t()
  defp clear_normal_pending(state, :normal), do: MingaEditor.KeyDispatch.cancel_pending(state)
  defp clear_normal_pending(state, :cua), do: state

  @spec resolve_scope_key(
          EditorState.t(),
          Scope.scope_name(),
          Scope.vim_state(),
          {non_neg_integer(), non_neg_integer()},
          non_neg_integer(),
          non_neg_integer()
        ) ::
          MingaEditor.Input.Handler.result()
  defp resolve_scope_key(state, :agent, vim_state, key, cp, mods) do
    case resolve_agent_binding(state, vim_state, key) do
      {:command, command} ->
        {:handled, Commands.execute(state, command)}

      {:prefix, prefix_node} ->
        {:handled,
         TraditionalWorkflow.install_agent_ui(
           state,
           UIState.set_prefix(state.workspace.agent_ui, prefix_node)
         )}

      :not_found ->
        resolve_unbound_agent_key(state, vim_state, cp, mods)
    end
  end

  # Keys the Agent scope does not bind: printable keys type into a focused
  # composer, readline keys edit its line in Vim Insert, and every other key
  # passes through so AgentNav can route semantic transcript navigation and
  # global Ctrl/Alt shortcuts keep their downstream handlers.
  @spec resolve_unbound_agent_key(
          EditorState.t(),
          Scope.vim_state(),
          non_neg_integer(),
          non_neg_integer()
        ) :: MingaEditor.Input.Handler.result()
  defp resolve_unbound_agent_key(state, vim_state, cp, mods) do
    focused? = state.workspace.agent_ui.panel.input_focused

    cond do
      vim_state in [:insert, :cua] and focused? and cp >= 32 and band(mods, @ctrl ||| @alt) == 0 ->
        handle_agent_self_insert(state, cp, mods)

      vim_state == :insert and focused? and Minga.Editing.LineEdit.edit_for_key({cp, mods}) ->
        {:handled,
         AgentPanel.composer_line_edit(state, Minga.Editing.LineEdit.edit_for_key({cp, mods}))}

      true ->
        {:passthrough, state}
    end
  end

  # dispatch_vim_key extracted to MingaEditor.Input.AgentPanel.dispatch_vim_key/3.

  # ── Agent self-insert (insert mode, printable chars) ───────────────────────

  @spec handle_agent_self_insert(EditorState.t(), non_neg_integer(), non_neg_integer()) ::
          {:handled, EditorState.t()}
  defp handle_agent_self_insert(state, ?@, mods) when band(mods, @ctrl ||| @alt ||| 0x08) == 0 do
    {:handled, AgentCommands.scope_trigger_mention(state)}
  end

  defp handle_agent_self_insert(state, ?/, mods) when band(mods, @ctrl ||| @alt ||| 0x08) == 0 do
    if AgentSubStates.slash_command_token_at_cursor?(state) do
      {:handled, AgentCommands.scope_trigger_slash_completion(state)}
    else
      state = Commands.execute(state, {:agent_self_insert, "/"})
      {:handled, AgentCommands.scope_trigger_slash_completion(state)}
    end
  end

  defp handle_agent_self_insert(state, cp, mods) do
    typed =
      if cp in 32..0x10FFFF and cp not in 0xD800..0xDFFF and
           band(mods, @ctrl ||| @alt ||| 0x08) == 0,
         do: <<cp::utf8>>

    {:handled,
     state
     |> AgentPanel.dispatch_prompt_via_mode_fsm(cp, mods)
     |> AgentSubStates.refresh_composer_completion(typed)}
  end

  # The tool approval sub-state handler lives in MingaEditor.Input.ToolApproval.

  # Agent side panel (editor scope) extracted to MingaEditor.Input.AgentPanel.

  # File tree scope dispatch extracted to MingaEditor.Input.FileTreeHandler.

  # ══════════════════════════════════════════════════════════════════════════
  # Shared helpers
  # ══════════════════════════════════════════════════════════════════════════

  # key_sequence_pending? and update_agent extracted to their respective
  # handler modules (AgentPanel, FileTreeHandler).

  # Mouse handling and file tree mouse helpers extracted to
  # MingaEditor.Input.FileTreeHandler.
end
