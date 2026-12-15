defmodule MingaEditor.Input.Target do
  @moduledoc "The focus lineage and physical targets attached to deferred frontend input."

  alias Minga.Buffer
  alias MingaEditor.FocusOwner
  alias MingaEditor.Input.Router
  alias MingaEditor.Mouse.Target.Text, as: TextTarget
  alias MingaEditor.Mouse.TextEvent
  alias MingaEditor.Renderer.TextInteractionIndex.Reader
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.State

  @type focus :: {term(), term(), term(), pid() | nil, atom(), term()}
  @type stamp :: :stream | :unbound | {:paste | :pointer | :pane, term()}

  @doc "Identifies the editor scope to which the ordered keyboard stream currently belongs."
  @spec focus(State.t()) :: focus()
  def focus(state) do
    workspace = state.workspace
    owner = FocusOwner.derive(state)
    # Document completion can arrive during a wait. It does not create a new
    # document owner; genuine prompts/pickers retain their own identities.
    owner =
      if owner.surface == :completion, do: %{owner | surface: :editor, generation: 0}, else: owner

    tab = Runtime.active_tab(state.shell_runtime)

    {Runtime.identity(state.shell_runtime), tab && tab.id, pane(state, workspace.windows.active),
     workspace.buffers.active, workspace.keymap_scope, owner}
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
      :composer -> state.workspace.agent_ui.panel.prompt_buffer
      _owner -> state.workspace.buffers.active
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
             :application_quit_decision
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
