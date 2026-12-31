defmodule MingaEditor.Input.WhichKey do
  @moduledoc """
  Gives an active which-key sequence first ownership of Escape, and walks a leader sequence that which-key holds itself.

  Escape closes which-key and cancels its pending sequence without reviving an unfinished Agent chord.

  Vim's `SPC` walks its leader sequence in the Normal mode state, so this handler passes those keys through. The CUA space leader and the mode pill keep none in the mode: the macOS chord and retract (`CUA.SpaceLeader`), the terminal retract window (`CUA.TUISpaceLeader`) and the pill (`open/1`) start the sequence with `{:leader_start, node, prefix}`, so the which-key state is its only record. This handler resolves the next key inside that node before any surface sees it: a command runs, a prefix advances, Backspace goes back up one group (and closes which-key at the top, without reaching the surface), and any other key closes which-key and passes through to the focused surface.
  """

  @behaviour MingaEditor.Input.Handler

  alias Minga.Keymap.Bindings
  alias MingaEditor.Commands
  alias MingaEditor.FocusOwner
  alias MingaEditor.Input.ExtensionShortcuts
  alias MingaEditor.Input.Router
  alias MingaEditor.Shell.Traditional.WhichKeyWorkflow
  alias MingaEditor.State.ModalOverlay
  alias MingaEditor.State.WhichKey

  @type state :: MingaEditor.Input.Handler.handler_state()
  @type key_prefix :: {map(), {WhichKey.owner(), WhichKey.generation()} | nil}

  @doc "Captures the pending prefix that owns the next key, independently of its presentation."
  @spec key_prefix(state()) :: key_prefix()
  def key_prefix(state) do
    mode_prefix =
      state
      |> MingaEditor.Editing.mode_state()
      |> Map.take([
        :count,
        :leader_keys,
        :prefix_keys,
        :pending,
        :describe_key,
        :pending_g,
        :text_object_modifier
      ])

    shell_prefix =
      case state do
        %{
          shell_runtime: %{
            state: %{whichkey: %WhichKey{node: node, owner: owner, generation: gen}}
          }
        }
        when node != nil ->
          {owner, gen}

        _state ->
          nil
      end

    {mode_prefix, shell_prefix}
  end

  @key_escape 27
  @key_backspace 127
  @leader_key {?\s, 0}

  @impl true
  @spec handle_key(state(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  def handle_key(
        %{shell_runtime: %{state: %{whichkey: %MingaEditor.State.WhichKey{owner: :mode_prefix}}}} =
          state,
        _codepoint,
        _modifiers
      ),
      do: {:passthrough, state}

  def handle_key(
        %{
          shell_runtime: %{state: %{whichkey: %MingaEditor.State.WhichKey{node: node} = whichkey}}
        } =
          state,
        codepoint,
        modifiers
      )
      when node != nil do
    if whichkey_blocked?(state, whichkey) do
      {:passthrough, state}
    else
      handle_active_whichkey(state, whichkey, codepoint, modifiers)
    end
  end

  def handle_key(state, _codepoint, _modifiers), do: {:passthrough, state}

  @doc "Routes a physical key through an open Which-key using the key's ingress capture."
  @spec handle_admitted_key(
          state(),
          non_neg_integer(),
          non_neg_integer(),
          ExtensionShortcuts.captured() | nil
        ) :: MingaEditor.Input.Handler.result()
  def handle_admitted_key(
        %{
          shell_runtime: %{
            state: %{
              whichkey: %WhichKey{owner: :scope, node: node, extension_scope: scope} = help
            }
          }
        } = state,
        codepoint,
        modifiers,
        captured
      )
      when codepoint != @key_escape and node != nil and scope != nil do
    if whichkey_blocked?(state, help),
      do: {:passthrough, state},
      else: continue_scope(state, help, {codepoint, modifiers}, captured)
  end

  def handle_admitted_key(state, codepoint, modifiers, _captured),
    do: handle_key(state, codepoint, modifiers)

  @spec handle_active_whichkey(state(), WhichKey.t(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  defp handle_active_whichkey(state, _whichkey, @key_escape, _modifiers),
    do: {:handled, WhichKeyWorkflow.abandon_sequence(state)}

  # A prompt or picker's own keys, opened by the mode pill, give every other key back to that prompt or picker
  # and close.
  defp handle_active_whichkey(
         state,
         %MingaEditor.State.WhichKey{owner: :scope},
         _codepoint,
         _modifiers
       ),
       do: {:passthrough, WhichKeyWorkflow.dismiss(state)}

  defp handle_active_whichkey(state, whichkey, codepoint, modifiers) do
    if which_key_leader?(state),
      do: continue_leader(state, whichkey, {codepoint, modifiers}),
      else: {:passthrough, state}
  end

  @spec whichkey_blocked?(state(), MingaEditor.State.WhichKey.t()) :: boolean()
  defp whichkey_blocked?(
         %{shell_runtime: %{state: %{modal: modal}}} = state,
         %MingaEditor.State.WhichKey{owner: owner}
       ) do
    exclusive = FocusOwner.exclusive_modal(state)
    mode = Minga.Editing.mode(state)

    cond do
      exclusive in [:conflict, :new_project, :onboarding, :act_menu, :quit_prompt] ->
        true

      mode == :search or visible_completion?(state, modal) ->
        true

      owner == :scope ->
        false

      exclusive in [:picker, :prompt, :mode_prompt] ->
        true

      true ->
        false
    end
  end

  defp whichkey_blocked?(_state, _whichkey), do: false

  # ── Mouse: the mode pill, rows and the breadcrumb ────────────────────────────

  @doc """
  Opens which-key at once, the way the mode pill does: the top-level leader groups, or the keys of the open prompt or picker.

  The leader starts at its root in which-key itself, in any mode and whatever has focus, without sending a key. A picker, a minibuffer prompt or the `:` command line shows its own scope's keys instead, because typing there edits text.
  """
  @spec open(state()) :: state()
  # The keys come from the same layers a key press resolves through, so a user override or a picker with nothing to
  # filter (whose keys are j, k and q) lists what its keys do.
  def open(%{shell_runtime: %{state: %{modal: modal}}} = state) do
    case FocusOwner.exclusive_modal(state) do
      exclusive
      when exclusive in [:conflict, :new_project, :onboarding, :act_menu, :quit_prompt] ->
        state

      :picker ->
        {:picker, %{picker_ui: picker}} = modal
        node = MingaEditor.State.Picker.keymap_node(picker, state.interaction.keymap_server)
        WhichKeyWorkflow.open_scope(state, node, "Picker")

      :prompt ->
        context = [keymap_server: state.interaction.keymap_server, prompt_list: false]
        node = Minga.Keymap.Scope.keymap_node(:prompt, :insert, context)
        WhichKeyWorkflow.open_scope(state, node, "Prompt")

      :mode_prompt ->
        if Minga.Editing.mode(state) == :command and not inline_overlay_active?(state) and
             not visible_completion?(state, modal) do
          node = Minga.Keymap.Scope.Prompt.keymap(:insert, prompt_list: true)
          WhichKeyWorkflow.open_scope(state, node, "Command line")
        else
          state
        end

      :none ->
        open_without_modal(state, modal)
    end
  end

  def open(state), do: state

  @spec open_without_modal(state(), ModalOverlay.t()) :: state()
  defp open_without_modal(state, modal) do
    if inline_overlay_active?(state) or visible_completion?(state, modal) or
         Minga.Editing.mode(state) == :search do
      state
    else
      case ExtensionShortcuts.help_context(state) do
        {node, name, captured} ->
          state
          |> ExtensionShortcuts.clear_prefix()
          |> WhichKeyWorkflow.open_scope(node, name, captured)

        nil ->
          open_leader(state)
      end
    end
  end

  @spec visible_completion?(state(), ModalOverlay.t()) :: boolean()
  defp visible_completion?(state, modal) do
    Minga.Editing.Completion.has_candidates?(ModalOverlay.completion(modal)) and
      Minga.Editing.inserting?(state)
  end

  @spec inline_overlay_active?(state()) :: boolean()
  defp inline_overlay_active?(state) do
    MingaEditor.Input.InlineOverlay.active(state, MingaEditor.Input.InlineEdit.spec()) != nil or
      MingaEditor.Input.InlineOverlay.active(state, MingaEditor.Input.InlineAsk.spec([])) != nil
  end

  # A pending completion trigger is dismissed before opening the leader; active completion owns focus above which-key.
  @spec dismiss_completion(state()) :: state()
  defp dismiss_completion(state), do: MingaEditor.CompletionHandling.dismiss(state)

  # The pill starts the leader in which-key itself, the way the CUA space leader does, and this handler walks it: no
  # key is sent to the mode or the focused surface, so nothing pending (`r` waiting for its target, a count, a
  # composer in Insert) can take one. Anything pending in the mode is dropped first, so it does not wait behind
  # which-key for the key after it. An operator waiting for its motion is cancelled, so the key after the leader command
  # is not read as its motion.
  @spec open_leader(state()) :: state()
  defp open_leader(state) do
    root = MingaEditor.KeyDispatch.leader_trie(state)

    state
    |> WhichKeyWorkflow.dismiss()
    |> dismiss_completion()
    |> MingaEditor.KeyDispatch.cancel_pending()
    |> Commands.execute({:leader_start, root, ["SPC"]})
    |> WhichKeyWorkflow.reveal_now()
  end

  @doc """
  Presses a which-key row's key, as if typed, while the panel on `path` is still the open one. A click on a panel that has since changed or closed does nothing.
  """
  @spec press(state(), String.t(), non_neg_integer(), non_neg_integer()) :: state()
  def press(
        %{shell_runtime: %{state: %{whichkey: %WhichKey{extension_scope: captured} = whichkey}}} =
          state,
        path,
        codepoint,
        modifiers
      )
      when captured != nil do
    if WhichKey.path(whichkey) == path do
      {_result, next} = continue_scope(state, whichkey, {codepoint, modifiers}, captured)
      next
    else
      state
    end
  end

  def press(state, path, codepoint, modifiers) do
    if open_path(state) == path,
      do: state |> close_scope_panel() |> Router.route_key(codepoint, modifiers),
      else: state
  end

  # A row of a prompt or picker's keys runs that key in the prompt or picker, so the panel closes first:
  # the key is meant for what is underneath (the Close row's esc closes the picker, not just the panel).
  @spec close_scope_panel(state()) :: state()
  defp close_scope_panel(
         %{shell_runtime: %{state: %{whichkey: %MingaEditor.State.WhichKey{owner: :scope}}}} =
           state
       ),
       do: WhichKeyWorkflow.dismiss(state)

  defp close_scope_panel(state), do: state

  @doc """
  Goes back up the breadcrumb to the crumb on `path`, one Backspace per level, while the open panel is below it.
  """
  @spec back(state(), String.t()) :: state()
  def back(
        %{shell_runtime: %{state: %{whichkey: %WhichKey{extension_scope: captured} = whichkey}}} =
          state,
        path
      )
      when captured != nil do
    if ExtensionShortcuts.current?(state, captured) do
      depth = length(whichkey.prefix_keys)

      case Enum.find(1..depth, &(WhichKey.crumb_path(whichkey, &1) == path)) do
        level when is_integer(level) and level < depth ->
          parent = Enum.at(whichkey.parents, depth - level - 1)
          WhichKeyWorkflow.progress(state, parent, Enum.take(whichkey.prefix_keys, level))

        _no_parent ->
          state
      end
    else
      state
    end
  end

  def back(state, path) do
    target = String.split(path, " ", trim: true)

    case open_path(state) do
      nil ->
        state

      open ->
        current = String.split(open, " ", trim: true)
        levels = length(current) - length(target)

        if levels > 0 and List.starts_with?(current, target),
          do: press_backspace(state, levels),
          else: state
    end
  end

  @spec press_backspace(state(), pos_integer()) :: state()
  defp press_backspace(state, times) do
    Enum.reduce_while(1..times, state, fn _time, acc ->
      next = Router.route_key(acc, @key_backspace, 0)

      if open_path(next) != nil and MingaEditor.Input.Target.replay_owner_unchanged?(acc, next),
        do: {:cont, next},
        else: {:halt, next}
    end)
  end

  @spec open_path(state()) :: String.t() | nil
  defp open_path(%{
         shell_runtime: %{state: %{whichkey: %MingaEditor.State.WhichKey{} = whichkey}}
       }),
       do: MingaEditor.State.WhichKey.path(whichkey)

  defp open_path(_state), do: nil

  @spec continue_scope(state(), WhichKey.t(), Bindings.key(), ExtensionShortcuts.captured() | nil) ::
          MingaEditor.Input.Handler.result()
  defp continue_scope(state, whichkey, key, captured) do
    binding = scope_binding(whichkey, key)
    scope = whichkey.extension_scope

    cond do
      Minga.Editing.owns_next_key?(state) or
          Minga.Editing.binding_state(state) not in [:normal, :cua] ->
        {:passthrough, WhichKeyWorkflow.dismiss(state)}

      binding == :not_found and (whichkey.parents == [] or key == @leader_key) ->
        {:passthrough, WhichKeyWorkflow.dismiss(state)}

      binding == :not_found or not ExtensionShortcuts.current?(state, scope) ->
        {:handled, WhichKeyWorkflow.dismiss(state)}

      ExtensionShortcuts.same_scope?(captured, scope) ->
        {:handled, apply_scope_binding(state, whichkey, key, binding)}

      true ->
        {:handled, state}
    end
  end

  @spec scope_binding(WhichKey.t(), Bindings.key()) ::
          :back | :not_found | {:prefix, Bindings.node_t()} | {:command, atom() | tuple()}
  defp scope_binding(%WhichKey{parents: [_ | _]}, {@key_backspace, 0}), do: :back
  defp scope_binding(whichkey, key), do: Bindings.lookup(whichkey.node, key)

  @spec apply_scope_binding(
          state(),
          WhichKey.t(),
          Bindings.key(),
          :back | {:prefix, Bindings.node_t()} | {:command, atom() | tuple()}
        ) :: state()
  defp apply_scope_binding(state, whichkey, _key, :back) do
    {:ok, parent, prefix_keys} = WhichKey.parent(whichkey)
    WhichKeyWorkflow.progress(state, parent, prefix_keys)
  end

  defp apply_scope_binding(state, whichkey, key, {:prefix, node}) do
    prefix_keys = List.insert_at(whichkey.prefix_keys, -1, Bindings.format_key(key))
    WhichKeyWorkflow.progress(state, node, prefix_keys)
  end

  defp apply_scope_binding(state, whichkey, _key, {:command, command}),
    do:
      state
      |> WhichKeyWorkflow.dismiss()
      |> ExtensionShortcuts.press_help(command, whichkey.extension_scope)

  # Vim's SPC walks its leader in the Normal mode state. The CUA space leader and the mode pill keep the leader only
  # in which-key, so this handler walks it.
  @spec which_key_leader?(state()) :: boolean()
  defp which_key_leader?(state), do: not Minga.Editing.in_leader?(state)

  @spec continue_leader(state(), MingaEditor.State.WhichKey.t(), Bindings.key()) ::
          MingaEditor.Input.Handler.result()
  defp continue_leader(state, whichkey, {@key_backspace, 0}) do
    case MingaEditor.State.WhichKey.parent(whichkey) do
      {:ok, parent, prefix_keys} ->
        {:handled, Commands.execute(state, {:leader_progress, parent, prefix_keys})}

      :top ->
        {:handled, Commands.execute(state, :leader_cancel)}
    end
  end

  defp continue_leader(state, %MingaEditor.State.WhichKey{node: node} = whichkey, key) do
    case Bindings.lookup(node, key) do
      {:command, command} ->
        {:handled, state |> Commands.execute(:leader_cancel) |> execute_command(command)}

      {:prefix, sub_node} ->
        prefix_keys = List.insert_at(whichkey.prefix_keys, -1, Bindings.format_key(key))
        {:handled, Commands.execute(state, {:leader_progress, sub_node, prefix_keys})}

      :not_found ->
        {:passthrough, Commands.execute(state, :leader_cancel)}
    end
  end

  @spec execute_command(state(), atom() | tuple()) :: state()
  defp execute_command(state, command) do
    case Commands.execute(state, command) do
      {state, _action} -> state
      state -> state
    end
  end
end
