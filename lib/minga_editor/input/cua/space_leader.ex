defmodule MingaEditor.Input.CUA.SpaceLeader do
  @moduledoc """
  Resolves physical native Space presses against the editor owner at key-down.

  A begin records authority but performs no edit. Only a tap, hardware repeat
  or chord can resolve the press. Intervening input or a change of owner,
  selection, cursor or buffer revision invalidates its authority.
  """

  alias Minga.Buffer
  alias Minga.Editing
  alias MingaEditor.Commands
  alias MingaEditor.Extension.NativeFocus
  alias MingaEditor.FocusOwner
  alias MingaEditor.Input.AgentHelp
  alias MingaEditor.Input.CUA.SpaceTarget
  alias MingaEditor.Input.DocumentSelection
  alias MingaEditor.Input.ExtensionShortcuts
  alias MingaEditor.Input.Router
  alias MingaEditor.Input.SessionDetails
  alias MingaEditor.Input.Target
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
          | admitted_gesture()

  @type admitted_gesture ::
          {:begin, NativeFocus.space_owner(), ExtensionShortcuts.space_admission() | nil}
          | {:chord, non_neg_integer(), non_neg_integer(), ExtensionShortcuts.captured() | nil}

  @type held :: %{
          phase: :pending | :repeating,
          shell: MingaEditor.Shell.Identity.t(),
          focus: Minga.RenderModel.UI.FocusOwner.t(),
          space_owner: NativeFocus.space_owner(),
          scope: atom(),
          model: module(),
          mode: Minga.Mode.mode(),
          mode_state: Minga.Mode.state(),
          target: SpaceTarget.t(),
          checkpoint: Minga.Buffer.Cursor.checkpoint() | nil,
          selection: DocumentSelection.t() | nil,
          space_suffix: ExtensionShortcuts.space_suffix() | nil,
          leader?: boolean()
        }

  @doc "Consumes a semantic phase of the current physical press. Stale resolutions do nothing."
  @spec handle_gesture(EditorState.t(), gesture()) :: EditorState.t()
  def handle_gesture(state, :begin),
    do: handle_gesture(state, {:begin, NativeFocus.space_owner(state), {:unclaimed, nil}})

  def handle_gesture(state, {:begin, :blocked, _admitted}), do: clear_held_space(state)

  def handle_gesture(state, {:begin, owner, admitted}) do
    state = ShellWorkflow.ensure_available(state)

    case capture(state, :pending) do
      %{space_owner: ^owner, space_suffix: suffix} = held ->
        if matches_admission?(admitted, suffix),
          do: hold_space(state, held),
          else: clear_held_space(state)

      _other ->
        clear_held_space(state)
    end
  end

  def handle_gesture(state, :cancel), do: clear_held_space(state)

  def handle_gesture(state, {:chord, codepoint, modifiers}),
    do: handle_gesture(state, {:chord, codepoint, modifiers, nil})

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

  @spec matches_admission?(
          ExtensionShortcuts.space_admission(),
          ExtensionShortcuts.space_suffix() | nil
        ) ::
          boolean()
  defp matches_admission?(suffix, suffix), do: true
  defp matches_admission?({:unclaimed, _}, nil), do: true

  # A preceding key can finish arming a physical prefix, but cannot present Help retroactively.
  defp matches_admission?({:unclaimed, capture}, {:physical, capture}), do: true
  defp matches_admission?(_admission, _suffix), do: false

  @doc "Cancels a pending native press when other input interrupts it."
  @spec clear_held_space(EditorState.t()) :: EditorState.t()
  def clear_held_space(%EditorState{} = state), do: hold_space(state, nil)

  @doc "Returns true when the space leader feature is active."
  @spec active?(map()) :: boolean()
  def active?(state) do
    Editing.active_model(state) == Editing.Model.CUA and
      Minga.Config.get(:space_leader) == :chord
  catch
    :exit, _ -> false
  end

  defp capture(state, phase), do: capture(state, phase, NativeFocus.space_owner(state))

  defp capture(_state, _phase, :blocked), do: nil

  defp capture(state, phase, space_owner) do
    workspace = state.workspace
    target = SpaceTarget.resolve(state)
    native_panel? = target != :overlay and is_tuple(space_owner)
    model = Editing.active_model(state)
    shell = Runtime.identity(state.shell_runtime)
    traditional? = shell.module == MingaEditor.Shell.Traditional

    selection =
      if not native_panel? and traditional? and model == Editing.Model.CUA and
           not Editing.describing_key?(state),
         do: DocumentSelection.capture(state)

    %{
      phase: phase,
      shell: shell,
      focus: FocusOwner.derive(state),
      space_owner: space_owner,
      scope: workspace.keymap_scope,
      model: model,
      mode: workspace.editing.mode,
      mode_state: workspace.editing.mode_state,
      target: target,
      checkpoint: if(selection, do: selection.checkpoint, else: checkpoint(target)),
      selection: selection,
      space_suffix: ExtensionShortcuts.capture_space_suffix(state),
      leader?:
        traditional? and active?(state) and target != :overlay and not AgentHelp.active?(state) and
          not SessionDetails.active?(state) and not Editing.owns_next_key?(state)
    }
  catch
    :exit, _ -> nil
  end

  defp checkpoint({kind, buffer}) when kind in [:buffer, :composer] and is_pid(buffer),
    do: Buffer.cursor_checkpoint(buffer)

  defp checkpoint(_target), do: nil

  defp resolve(state, %{phase: :pending} = held, :tap), do: type_space(state, held)

  defp resolve(state, %{phase: :pending, leader?: true} = held, {:chord, cp, mods, _} = chord) do
    trie = MingaEditor.KeyDispatch.leader_trie(state)

    case Map.get(trie.children, {cp, mods}) do
      nil -> replay(state, held, chord)
      node -> enter_leader(state, trie, node, {cp, mods})
    end
  end

  defp resolve(state, %{phase: :pending} = held, {:chord, _, _, _} = chord),
    do: replay(state, held, chord)

  # The first hardware repeat represents the original press plus its first
  # repeat. Further repeats are literal spaces, never chords. Keep authority
  # only if typing did not move to a different surface.
  defp resolve(state, %{phase: :pending} = held, :repeat_initial) do
    state = replay(state, held, :repeat_initial)
    continue_repeat(state, held)
  end

  defp resolve(state, %{phase: :repeating} = held, :repeat_next) do
    state = type_space(state, held)
    continue_repeat(state, held)
  end

  defp resolve(state, _held, _gesture), do: state

  defp continue_repeat(state, held) do
    case capture(state, :repeating) do
      %{
        shell: shell,
        focus: focus,
        space_owner: space_owner,
        scope: scope,
        target: target,
        space_suffix: suffix
      } = next
      when shell == held.shell and focus == held.focus and space_owner == held.space_owner and
             scope == held.scope and target == held.target and suffix == held.space_suffix ->
        hold_space(state, next)

      _changed ->
        state
    end
  end

  defp type_space(state, held, phase \\ :first)

  defp type_space(state, %{space_suffix: {_owner, shortcut}}, :first),
    do: Router.route_admitted_key(state, ?\s, 0, shortcut)

  defp type_space(
         state,
         %{model: Editing.Model.CUA, space_owner: {_, _, _}, target: target},
         _phase
       )
       when target != :overlay do
    if Editing.describing_key?(state), do: Router.route_key(state, ?\s, 0), else: state
  end

  # The first effect already resolved a selection or prefix. The repeat goes
  # through the same surface, but must not resolve that selection or prefix again.
  defp type_space(state, _held, :repeat_initial),
    do: Router.route_admitted_key(state, ?\s, 0, nil)

  defp type_space(state, %{selection: nil}, :first), do: Router.route_key(state, ?\s, 0)

  defp type_space(state, %{selection: selection}, :first),
    do: DocumentSelection.replace(state, selection, " ")

  defp replay(state, held, next) do
    updated = type_space(state, held)

    # Stop the second key when a selection guard or owner transition preempts space.
    if (held.selection != nil and Editing.selecting?(updated)) or
         held.space_owner != NativeFocus.space_owner(updated) or
         not Target.replay_owner_unchanged?(state, updated) do
      updated
    else
      case next do
        :repeat_initial ->
          type_space(updated, held, :repeat_initial)

        {:chord, codepoint, modifiers, shortcut} ->
          Router.route_admitted_key(updated, codepoint, modifiers, shortcut)
      end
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
end
