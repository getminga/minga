defmodule MingaEditor.Input.CUA.SpaceLeader do
  @moduledoc """
  Resolves physical native Space presses against the editor owner at key-down.

  A begin records authority but performs no edit. Only a tap, hardware repeat
  or chord can resolve the press. Intervening input or a change of owner,
  selection, cursor or buffer revision invalidates its authority.
  """

  alias Minga.Buffer
  alias Minga.Keymap
  alias MingaEditor.Commands
  alias MingaEditor.FocusOwner
  alias MingaEditor.Input.AgentHelp
  alias MingaEditor.Input.CUA.SpaceTarget
  alias MingaEditor.Input.DocumentSelection
  alias MingaEditor.Input.Router
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Workflow, as: ShellWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Interaction

  @type gesture ::
          :begin
          | :tap
          | :repeat_initial
          | :repeat_next
          | :cancel
          | {:chord, non_neg_integer(), non_neg_integer()}

  @type held :: %{
          phase: :pending | :repeating,
          shell: MingaEditor.Shell.Identity.t(),
          focus: Minga.RenderModel.UI.FocusOwner.t(),
          scope: atom(),
          model: module(),
          mode: Minga.Mode.mode(),
          mode_state: Minga.Mode.state(),
          target: SpaceTarget.t(),
          checkpoint: Minga.Buffer.Cursor.checkpoint() | nil,
          selection: DocumentSelection.t() | nil,
          leader?: boolean()
        }

  @doc "Consumes a semantic phase of the current physical press. Stale resolutions do nothing."
  @spec handle_gesture(EditorState.t(), gesture()) :: EditorState.t()
  def handle_gesture(state, :begin) do
    state = ShellWorkflow.ensure_available(state)
    hold_space(state, capture(state, :pending))
  end

  def handle_gesture(state, :cancel), do: clear_held_space(state)

  def handle_gesture(state, gesture) do
    state = ShellWorkflow.ensure_available(state)
    held = state.interaction.native_space
    state = clear_held_space(state)

    if held != nil and held == capture(state, held.phase) do
      resolve(state, held, gesture)
    else
      state
    end
  end

  @doc "Cancels a pending native press when other input interrupts it."
  @spec clear_held_space(EditorState.t()) :: EditorState.t()
  def clear_held_space(%EditorState{} = state), do: hold_space(state, nil)

  @doc "Returns true when the space leader feature is active."
  @spec active?(map()) :: boolean()
  def active?(state) do
    Minga.Editing.active_model(state) == Minga.Editing.Model.CUA and
      Minga.Config.get(:space_leader) == :chord
  catch
    :exit, _ -> false
  end

  defp capture(state, phase) do
    workspace = state.workspace
    target = SpaceTarget.resolve(state)
    model = Minga.Editing.active_model(state)
    shell = Runtime.identity(state.shell_runtime)
    traditional? = shell.module == MingaEditor.Shell.Traditional

    selection =
      if traditional? and model == Minga.Editing.Model.CUA,
        do: DocumentSelection.capture(state)

    %{
      phase: phase,
      shell: shell,
      focus: FocusOwner.derive(state),
      scope: workspace.keymap_scope,
      model: model,
      mode: workspace.editing.mode,
      mode_state: workspace.editing.mode_state,
      target: target,
      checkpoint: if(selection, do: selection.checkpoint, else: checkpoint(target)),
      selection: selection,
      leader?:
        traditional? and active?(state) and target != :overlay and not AgentHelp.active?(state) and
          not Minga.Editing.owns_next_key?(state)
    }
  catch
    :exit, _ -> nil
  end

  defp checkpoint({kind, buffer}) when kind in [:buffer, :composer] and is_pid(buffer),
    do: Buffer.cursor_checkpoint(buffer)

  defp checkpoint(_target), do: nil

  defp resolve(state, %{phase: :pending} = held, :tap), do: type_space(state, held)

  defp resolve(state, %{phase: :pending, leader?: true} = held, {:chord, codepoint, modifiers}) do
    trie = leader_trie(state)

    case Map.get(trie.children, {codepoint, modifiers}) do
      nil -> replay(state, held, codepoint, modifiers)
      node -> enter_leader(state, trie, node, {codepoint, modifiers})
    end
  end

  defp resolve(state, %{phase: :pending} = held, {:chord, codepoint, modifiers}),
    do: replay(state, held, codepoint, modifiers)

  # The first hardware repeat represents the original press plus its first
  # repeat. Further repeats are literal spaces, never chords. Keep authority
  # only if typing did not move to a different surface.
  defp resolve(state, %{phase: :pending} = held, :repeat_initial) do
    state = replay(state, held, ?\s, 0)
    continue_repeat(state, held)
  end

  defp resolve(state, %{phase: :repeating} = held, :repeat_next) do
    state = type_space(state, held)
    continue_repeat(state, held)
  end

  defp resolve(state, _held, _gesture), do: state

  defp continue_repeat(state, held) do
    case capture(state, :repeating) do
      %{shell: shell, focus: focus, scope: scope, target: target} = next
      when shell == held.shell and focus == held.focus and scope == held.scope and
             target == held.target ->
        hold_space(state, next)

      _changed ->
        state
    end
  end

  defp type_space(state, %{selection: nil}), do: Router.route_key(state, ?\s, 0)

  defp type_space(state, %{selection: selection}),
    do: DocumentSelection.replace(state, selection, " ")

  defp replay(state, held, codepoint, modifiers) do
    updated = type_space(state, held)

    # Stop the second key when a selection guard or owner transition preempts space.
    if (held.selection != nil and Minga.Editing.selecting?(updated)) or
         not MingaEditor.Input.Target.replay_owner_unchanged?(state, updated) do
      updated
    else
      Router.route_key(updated, codepoint, modifiers)
    end
  end

  # Which-key opens on the group the key named, one level below SPC, so Backspace goes back up to SPC.
  defp enter_leader(state, root, node, key) do
    if node.command != nil do
      case Commands.execute(state, node.command) do
        s when is_map(s) -> s
        {s, _action} -> s
      end
    else
      state
      |> Commands.execute({:leader_start, root, ["SPC"]})
      |> Commands.execute(
        {:leader_progress, node, ["SPC", Minga.Keymap.Bindings.format_key(key)]}
      )
    end
  end

  defp hold_space(%EditorState{interaction: %{native_space: target}} = state, target),
    do: state

  defp hold_space(%EditorState{} = state, target),
    do: %{state | interaction: Interaction.put_native_space(state.interaction, target)}

  defp leader_trie(state) do
    Keymap.leader_trie(state.interaction.keymap_server)
  catch
    :exit, _ ->
      Minga.Log.warning(:config, "leader_trie unavailable; SPC bindings disabled this frame")
      Minga.Keymap.Bindings.new()
  end
end
