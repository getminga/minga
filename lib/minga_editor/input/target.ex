defmodule MingaEditor.Input.Target do
  @moduledoc "The focus lineage and physical targets attached to deferred frontend input."

  alias Minga.Buffer
  alias Minga.RenderModel.UI.FocusOwner, as: NativeFocusOwner
  alias MingaEditor.Extension.Sidebar.View
  alias MingaEditor.FocusOwner
  alias MingaEditor.Input.Router
  alias MingaEditor.Mouse.Target.Text, as: TextTarget
  alias MingaEditor.Mouse.TextEvent
  alias MingaEditor.Renderer.TextInteractionIndex.Reader
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.State

  @type focus :: {term(), term(), term(), pid() | nil, atom(), term()}
  @type stamp :: :stream | :unbound | {:paste | :pointer | :pane, term()}

  @typep modal_identity ::
           :none
           | :picker
           | :prompt
           | :command_prompt
           | {:picker, non_neg_integer()}
           | {:prompt, non_neg_integer()}
           | {:conflict, pid() | nil, term(), term()}

  @typep prompt_mode ::
           :command
           | :eval
           | :search_prompt
           | :delete_confirm
           | :substitute_confirm
           | :extension_confirm
           | :tool_confirm

  @typedoc """
  Fine-grained owner identity captured around each step of a multi-key replay.

  Unlike `focus/1`, this distinguishes successive conflict modals for different buffers or openings, distinguishes prompt/confirm modes, and treats `:command_completion` refreshes as one `:prompt` owner so multi-character Ex commands replay completely.
  """
  @type replay_owner :: %{
          focus: focus(),
          modal: modal_identity(),
          quit_generation: non_neg_integer() | nil,
          prompt_mode: prompt_mode() | nil
        }

  @doc "Identifies the editor scope to which the ordered keyboard stream currently belongs."
  @spec focus(State.t()) :: focus()
  def focus(state) do
    workspace = state.workspace
    owner = focus_identity(FocusOwner.derive(state), state.extension_surfaces.sidebar_view)
    tab = Runtime.active_tab(state.shell_runtime)

    {Runtime.identity(state.shell_runtime), tab && tab.id, pane(state, workspace.windows.active),
     workspace.buffers.active, workspace.keymap_scope, owner}
  end

  @spec focus_identity(NativeFocusOwner.t(), View.t()) :: NativeFocusOwner.t()
  defp focus_identity(%{surface: :completion} = owner, _view),
    do: %{owner | surface: :editor, generation: 0}

  # Sessions and extension sidebars share a native focus surface. Parked input needs the extension's lifetime identity.
  defp focus_identity(
         %{surface: :sessions_sidebar} = owner,
         %View{entry: %{focused?: true}, slot: %{card_id: card_id}}
       ),
       do: %{owner | generation: card_id}

  defp focus_identity(owner, _view), do: owner

  @doc "Captures fine-grained ownership around each step of a multi-key replay."
  @spec replay_owner(State.t()) :: replay_owner()
  def replay_owner(state) do
    {shell_id, tab_id, pane_id, active_buf, keymap_scope, owner} = focus(state)

    # Command completion rotates its generation while typing inside :command.
    normalized_owner =
      if owner.surface == :command_completion,
        do: %{owner | surface: :prompt, generation: 0},
        else: owner

    %{
      focus: {shell_id, tab_id, pane_id, active_buf, keymap_scope, normalized_owner},
      modal: modal_identity(state),
      quit_generation: quit_generation(state),
      prompt_mode: prompt_mode(state)
    }
  end

  @doc "Returns true when key replay kept the exact same fine-grained input owner."
  @spec replay_owner_unchanged?(State.t(), State.t()) :: boolean()
  def replay_owner_unchanged?(before_state, after_state),
    do: replay_owner(before_state) == replay_owner(after_state)

  @doc """
  Returns true when native text-commit key replay may proceed to the next character.

  Allows an active leader sequence to hand focus off to the picker or prompt it opened on the same window and buffer, while halting immediately on any other modal, conflict, quit prompt, or focus change.
  """
  @spec text_commit_owner_unchanged?(State.t(), State.t()) :: boolean()
  def text_commit_owner_unchanged?(before_state, after_state) do
    before_owner = replay_owner(before_state)
    after_owner = replay_owner(after_state)

    before_owner == after_owner or
      (leader_open?(before_state) and not leader_open?(after_state) and
         which_key_leader_handoff?(before_owner, after_owner))
  end

  @spec which_key_leader_handoff?(replay_owner(), replay_owner()) :: boolean()
  defp which_key_leader_handoff?(
         %{
           modal: :none,
           quit_generation: nil,
           focus: {shell_id, tab_id, pane_id, buf, scope, %{surface: before_surface}}
         },
         %{
           quit_generation: nil,
           focus: {shell_id, tab_id, pane_id, buf, scope, _after_focus},
           modal: after_modal,
           prompt_mode: after_prompt
         }
       )
       when before_surface != :act_menu do
    case after_modal do
      {:picker, _} -> true
      :picker -> true
      {:prompt, _} -> true
      :prompt -> true
      :command_prompt -> true
      :none -> after_prompt in [:command, :eval, :search_prompt]
      _ -> false
    end
  end

  defp which_key_leader_handoff?(_before_owner, _after_owner), do: false

  @spec modal_identity(State.t()) :: modal_identity()
  defp modal_identity(state) do
    case Runtime.state(state.shell_runtime) do
      %MingaEditor.Shell.Traditional.State{modal: modal} -> payload_identity(modal)
      _ -> :none
    end
  end

  @spec payload_identity(MingaEditor.State.ModalOverlay.t()) :: modal_identity()
  defp payload_identity(
         {:conflict,
          %MingaEditor.State.ModalOverlay.Conflict{
            buffer: buffer,
            owner: owner,
            opened_at: opened_at
          }}
       ),
       do: {:conflict, buffer, owner, opened_at}

  defp payload_identity({:picker, %{picker_ui: %{activation_offer: %{generation: gen}}}}),
    do: {:picker, gen}

  defp payload_identity({:picker, _}), do: :picker
  defp payload_identity({:prompt, %{prompt_ui: %{generation: gen}}}), do: {:prompt, gen}
  defp payload_identity({:prompt, _}), do: :prompt
  defp payload_identity({:command_completion, _}), do: :command_prompt
  defp payload_identity(_), do: :none

  @spec quit_generation(State.t()) :: non_neg_integer() | nil
  defp quit_generation(%{
         session: %{pending_quit: %MingaEditor.State.QuitPrompt{generation: gen}}
       }),
       do: gen

  defp quit_generation(_), do: nil

  @spec prompt_mode(State.t()) :: prompt_mode() | nil
  defp prompt_mode(%{workspace: %{editing: %{mode: mode}}})
       when mode in [
              :command,
              :eval,
              :search_prompt,
              :delete_confirm,
              :substitute_confirm,
              :extension_confirm,
              :tool_confirm
            ],
       do: mode

  defp prompt_mode(_), do: nil

  @spec leader_open?(State.t()) :: boolean()
  defp leader_open?(state) do
    whichkey_open? =
      case Runtime.state(state.shell_runtime) do
        %MingaEditor.Shell.Traditional.State{whichkey: %{node: node}} when node != nil ->
          true

        _ ->
          false
      end

    whichkey_open? or Minga.Editing.in_leader?(state)
  end

  @doc "Captures a paste destination without freezing the caret or editing mode ahead of earlier input."
  @spec paste(State.t()) :: tuple()
  def paste(state) do
    {focus(state), paste_buffer(state), state.workspace.agent_ui.panel.input_focused,
     state.last_conversation, MingaEditor.Agent.QuestionResponse.focused(state)}
  end

  @doc "The buffer that can receive focused paste, including a composer."
  @spec paste_buffer(State.t()) :: pid() | nil
  def paste_buffer(state) do
    case FocusOwner.buffer_edit_target(state) do
      :composer -> MingaEditor.Agent.UIState.Panel.input_buffer(state.workspace.agent_ui.panel)
      :document -> state.workspace.buffers.active
      :none -> nil
    end
  end

  @doc "Resolves native text geometry while the submitted presentation is still leased."
  @spec resolve_text(State.t(), TextEvent.t()) ::
          MingaEditor.Renderer.TextPresentation.target() | nil
  def resolve_text(%{render: %{text_interaction_reader: reader}}, event) when reader != nil do
    if TextEvent.targetless_release?(event) do
      nil
    else
      case Reader.resolve(reader, event) do
        {:ok, target} -> target
        {:error, _reason} -> nil
      end
    end
  end

  def resolve_text(_state, _event), do: nil

  @doc "Attaches the original physical target or logical stream position to deferred input."
  @spec capture(State.t(), tuple()) :: {tuple(), stamp()}
  def capture(state, {:mouse_event, row, col, button, _, type, _} = event),
    do: {event, {:pointer, Router.mouse_target(state, row, col, button, type)}}

  def capture(state, {:editor_text_event, %TextEvent{window_id: id} = event}) do
    target = resolve_text(state, event)
    {{:resolved_text_event, event, target}, {:pane, text_target(state, id, target)}}
  end

  def capture(state, {kind, id, _, _} = event) when kind in [:scroll_batch, :horizontal_pan],
    do: {event, {:pane, pane(state, id)}}

  def capture(state, {:paste_event, _} = event), do: {event, {:paste, paste(state)}}
  def capture(state, {:paste_event, _, _} = event), do: {event, {:paste, paste(state)}}

  def capture(state, {:gui_action, {:witnessed, _witness, action}} = event) do
    {_inner, stamp} = capture(state, {:gui_action, action})
    {event, stamp}
  end

  def capture(state, {:gui_action, {:text_commit, _origin, _}} = event),
    do: {event, {:paste, paste(state)}}

  def capture(state, {:gui_action, {:execute_command, command}} = event)
      when command in [
             "paste_system_clipboard",
             "paste_before",
             "paste_after",
             "undo",
             "redo",
             "select_all"
           ],
      do: {event, {:paste, paste(state)}}

  def capture(state, {:gui_action, action} = event) when action in [:cmd_copy, :cmd_cut],
    do: {event, {:paste, paste(state)}}

  def capture(state, {:gui_action, {command, _}} = event)
      when command in [:search_replace, :search_replace_all],
      do: {event, {:paste, paste(state)}}

  # A frontend barrier still needs an acknowledgement when preceding actions
  # retire. Resize and quit are not actions on the focused document either.
  def capture(_state, event)
      when elem(event, 0) in [
             :input_barrier,
             :resize,
             :application_quit_request,
             :application_quit_decision,
             :drop_image_prepared
           ],
      do: {event, :unbound}

  def capture(_state, event), do: {event, :stream}

  @doc "Checks a stamped event without looking for a replacement target."
  @spec current?(State.t(), tuple(), stamp(), boolean()) :: boolean()
  def current?(_state, _event, :unbound, _same_epoch), do: true
  def current?(_state, _event, _stamp, false), do: false
  def current?(_state, _event, :stream, true), do: true
  def current?(state, _event, {:paste, target}, true), do: target == paste(state)

  def current?(state, {:mouse_event, row, col, button, _, type, _}, {:pointer, target}, true),
    do: target == Router.mouse_target(state, row, col, button, type)

  def current?(
        state,
        {:resolved_text_event, %TextEvent{window_id: id}, target},
        {:pane, stamp},
        true
      ),
      do: stamp == text_target(state, id, target)

  def current?(state, {_kind, id, _, _}, {:pane, target}, true), do: target == pane(state, id)

  @doc "Checks whether a predecessor removed the source rather than merely moving focus."
  @spec closed?(focus() | nil, State.t()) :: boolean()
  def closed?(nil, _state), do: false

  def closed?({_shell, tab, pane, buffer, _scope, _owner}, state) do
    active = Runtime.active_tab(state.shell_runtime)

    if tab == (active && active.id) do
      (pane != nil and pane(state, elem(pane, 0)) == nil) or
        (is_pid(buffer) and buffer != state.workspace.buffers.active and
           buffer not in state.workspace.buffers.list)
    else
      tabs = Runtime.traditional_tab_bar(state.shell_runtime)
      tab != nil and tabs != nil and MingaEditor.State.TabBar.get(tabs, tab) == nil
    end
  end

  @doc "Identity of the pane and its exact content, independent of focus or cursor."
  @spec pane(State.t(), term()) :: tuple() | nil
  def pane(state, id) do
    case Map.fetch(state.workspace.windows.map, id) do
      {:ok, window} -> {id, window.accessibility_generation, window.content}
      :error -> nil
    end
  end

  @spec text_target(
          State.t(),
          non_neg_integer(),
          MingaEditor.Renderer.TextPresentation.target() | nil
        ) ::
          tuple()
  defp text_target(state, id, target) do
    pane = pane(state, id)

    revision =
      case {target, pane} do
        {%TextTarget{buffer: buffer}, _pane} -> revision(buffer)
        {{:fold_capsule, %TextTarget{buffer: buffer}}, _pane} -> revision(buffer)
        {{:block_action, _, _, _}, {_, _, {:buffer, buffer}}} -> revision(buffer)
        _not_source_backed -> nil
      end

    {pane, revision}
  end

  @spec revision(pid()) :: {non_neg_integer(), non_neg_integer()} | :unavailable
  defp revision(buffer) do
    Buffer.sync_revision(buffer)
  catch
    :exit, _reason -> :unavailable
  end
end
