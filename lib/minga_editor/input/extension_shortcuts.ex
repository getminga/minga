defmodule MingaEditor.Input.ExtensionShortcuts do
  @moduledoc "Routes physical keys and scoped Help through the selected extension's acknowledged action offer."

  alias Minga.Config.Advice
  alias Minga.Editing
  alias Minga.Extension.Publication
  alias Minga.Keymap.{Active, Bindings, ExtensionShortcuts}
  alias MingaEditor.Extension.{NativeFocus, PanelOffers, Sidebar}
  alias MingaEditor.Extension.Sidebar.Offers, as: SidebarOffers
  alias MingaEditor.FocusOwner
  alias MingaEditor.Input.Sidebar, as: SidebarInput
  alias MingaEditor.KeyDispatch
  alias MingaEditor.State
  alias MingaEditor.State.Interaction
  alias MingaEditor.State.WhichKey

  @leader_key {32, 0}
  @typep witness ::
           {:sidebar, SidebarOffers.keyboard_witness()} | {:panel, PanelOffers.keyboard_witness()}
  @typep actions :: %{atom() => String.t()}
  @typep binding :: :not_found | {:command, atom() | tuple()} | {:prefix, Bindings.node_t()}
  @type shortcut :: %{
          binding: binding(),
          actions: actions(),
          scope: ExtensionShortcuts.scope(),
          witness: witness() | nil,
          revision: Active.routing_revision()
        }
  @type captured ::
          shortcut()
          | {:unavailable, ExtensionShortcuts.scope()}
          | {:unbound_card, NativeFocus.occurrence()}
  @type prefix :: {Bindings.node_t(), shortcut()}
  @type space_suffix :: {:physical | {:help, String.t()}, captured()}
  @type space_admission :: space_suffix() | {:unclaimed, captured() | nil}

  @doc "Captures the binding and acknowledged offer before any ordered predecessors run."
  @spec capture_key(State.t(), Bindings.key()) :: captured() | nil
  def capture_key(state, key) do
    case binding_snapshot(state) do
      {node, _title, actions, scope, revision, witness} ->
        %{
          binding: Bindings.lookup(node, key),
          actions: actions,
          scope: scope,
          revision: revision,
          witness: witness
        }

      nil ->
        case NativeFocus.occurrence(state) do
          {:card, _, _} = card -> {:unbound_card, card}
          _other -> nil
        end

      unavailable ->
        unavailable
    end
  end

  @doc "Admits the physical Space before ordered predecessors can open or change Help."
  @spec admit_space(State.t()) :: space_admission()
  def admit_space(state),
    do: capture_space_suffix(state) || {:unclaimed, capture_key(state, @leader_key)}

  @doc "Captures the scoped prefix that owns a physical Space, including an exact visible Help continuation."
  @spec capture_space_suffix(State.t()) :: space_suffix() | nil
  def capture_space_suffix(
        %{
          shell_runtime: %{
            state: %{whichkey: %WhichKey{show: true, extension_scope: scope} = help}
          }
        } =
          state
      )
      when scope != nil do
    case Bindings.lookup(help.node, @leader_key) do
      :not_found -> capture_physical_space_suffix(state)
      _claimed -> {{:help, WhichKey.path(help)}, scope}
    end
  end

  def capture_space_suffix(state), do: capture_physical_space_suffix(state)

  @spec capture_physical_space_suffix(State.t()) :: space_suffix() | nil
  defp capture_physical_space_suffix(
         %{interaction: %{extension_shortcut_prefix: {node, _first}}} = state
       ) do
    with binding when binding != :not_found <- Bindings.lookup(node, @leader_key),
         captured
         when captured != nil and not (is_tuple(captured) and elem(captured, 0) == :unbound_card) <-
           capture_key(state, @leader_key) do
      {:physical, captured}
    else
      _unclaimed -> nil
    end
  end

  defp capture_physical_space_suffix(_state), do: nil

  @doc "Pins the shown scoped help to the same offer and keymap as a physical press."
  @spec help_context(State.t()) :: {Bindings.node_t(), String.t(), shortcut()} | nil
  def help_context(state) do
    case binding_snapshot(state) do
      {node, title, actions, scope, revision, witness} when witness != nil ->
        {node, title,
         %{
           binding: :not_found,
           actions: actions,
           scope: scope,
           revision: revision,
           witness: witness
         }}

      _unavailable ->
        nil
    end
  end

  @doc "Cancels the pending physical shortcut sequence."
  @spec clear_prefix(State.t()) :: State.t()
  def clear_prefix(state), do: put_prefix(state, nil)

  @doc "Activates a displayed help command under its original offer, never as a fresh key."
  @spec press_help(State.t(), atom() | tuple(), shortcut()) :: State.t()
  def press_help(state, command, captured) do
    {:handled, next} = run_binding(put_prefix(state, nil), {:command, command}, captured)
    next
  end

  @typep focused_scope ::
           {Publication.source(), ExtensionShortcuts.scope(), String.t(), witness() | nil}
  @typep binding_snapshot ::
           {Bindings.node_t(), String.t(), actions(), ExtensionShortcuts.scope(),
            Active.routing_revision(), witness() | nil}
           | {:unavailable, ExtensionShortcuts.scope()}
           | nil

  @spec binding_snapshot(State.t()) :: binding_snapshot()
  defp binding_snapshot(state),
    do: binding_snapshot(focused_scope(state), state.interaction.keymap_server)

  @spec binding_snapshot(focused_scope() | nil, GenServer.server()) :: binding_snapshot()
  defp binding_snapshot(nil, _server), do: nil

  defp binding_snapshot({source, scope, title, witness}, server) do
    read = fn ->
      with %{trie: defaults, actions: actions} <- Active.focused_shortcuts(server, source, scope) do
        {defaults, Active.scope_trie(server, scope, :normal), actions}
      end
    end

    case Active.read_routing(server, read) do
      {:ok, revision, {defaults, overrides, actions}} ->
        {ExtensionShortcuts.effective_trie(defaults, overrides), title, actions, scope, revision,
         witness}

      {:ok, _revision, nil} ->
        nil

      :unavailable ->
        {:unavailable, scope}
    end
  end

  @spec focused_scope(State.t()) :: focused_scope() | nil
  defp focused_scope(state) do
    case NativeFocus.keyboard_scope(state) do
      {{source, scope, title}, witness} ->
        {source, scope, title, witness}

      :unbound ->
        nil

      :legacy ->
        sidebar_scope(state)
    end
  end

  @spec sidebar_scope(State.t()) :: focused_scope() | nil
  defp sidebar_scope(state) do
    with %{surface: :sessions_sidebar} <- FocusOwner.derive(state),
         %{
           id: id,
           source: {:extension, _} = source,
           input_handler: handler,
           display_name: title,
           focused?: true
         }
         when handler in [nil, SidebarInput] <- Sidebar.active_in_editor(state) do
      witness = SidebarOffers.keyboard_witness(state)
      {source, {:sidebar, id}, title, if(witness, do: {:sidebar, witness})}
    else
      _unfocused -> nil
    end
  end

  @doc "Whether the key belongs to a native card, including a captured key whose focus has moved."
  @spec card_input?(State.t(), captured() | nil) :: boolean()
  def card_input?(_state, {:unbound_card, _}), do: true
  def card_input?(_state, %{scope: {kind, _}}) when kind in [:panel, :semantic_panel], do: true

  def card_input?(_state, {:unavailable, {kind, _}}) when kind in [:panel, :semantic_panel],
    do: true

  def card_input?(state, _captured), do: match?({:card, _, _}, NativeFocus.occurrence(state))

  @doc "Uses only the shortcut captured for this physical key."
  @spec handle_admitted_key(State.t(), Bindings.key(), captured() | nil) ::
          MingaEditor.Input.Handler.result()
  def handle_admitted_key(state, key, captured) do
    cond do
      Editing.owns_next_key?(state) or Editing.binding_state(state) not in [:normal, :cua] ->
        {:passthrough, put_prefix(state, nil)}

      pending = state.interaction.extension_shortcut_prefix ->
        continue_prefix(state, key, pending, captured)

      match?({:unbound_card, _}, captured) ->
        if NativeFocus.occurrence(state) == elem(captured, 1),
          do: {:passthrough, state},
          else: {:handled, state}

      key == @leader_key or captured == nil ->
        {:passthrough, state}

      match?({:unavailable, _}, captured) ->
        {:handled, state}

      true ->
        run_binding(state, captured.binding, captured)
    end
  end

  @spec continue_prefix(State.t(), Bindings.key(), prefix(), captured() | nil) ::
          MingaEditor.Input.Handler.result()
  defp continue_prefix(
         state,
         key,
         {node, %{witness: witness, revision: revision} = first},
         captured
       ) do
    state = put_prefix(state, nil)
    binding = Bindings.lookup(node, key)

    cond do
      binding == :not_found and not current?(state, first) ->
        handle_admitted_key(state, key, captured)

      binding == :not_found and key == @leader_key ->
        {:passthrough, state}

      binding == :not_found ->
        {:handled, state}

      match?(%{witness: ^witness, revision: ^revision}, captured) and current?(state, first) ->
        run_binding(state, binding, first)

      true ->
        {:handled, state}
    end
  end

  @spec run_binding(State.t(), binding(), shortcut()) :: MingaEditor.Input.Handler.result()
  defp run_binding(state, :not_found, _captured), do: {:passthrough, state}

  defp run_binding(state, {:prefix, node}, captured) do
    # A prefix without an ACK still owns its suffix. That suffix must not
    # become a new binding on a replacement contribution.
    {:handled, put_prefix(state, {node, captured})}
  end

  defp run_binding(state, {:command, command}, captured) do
    if current?(state, captured) do
      case Map.fetch(captured.actions, command) do
        {:ok, action} -> {:handled, dispatch_declared(state, command, action, captured)}
        :error -> {:handled, KeyDispatch.dispatch_command(state, command)}
      end
    else
      {:handled, state}
    end
  end

  @spec dispatch_declared(State.t(), atom(), String.t(), shortcut()) :: State.t()
  defp dispatch_declared(state, _command, action, %{witness: {:sidebar, witness}}),
    do: SidebarOffers.dispatch_key(state, witness, action)

  defp dispatch_declared(state, command, action, %{witness: {:panel, witness}} = captured) do
    execute = fn editor ->
      if current?(editor, captured),
        do: PanelOffers.dispatch_key(editor, witness, action),
        else: editor
    end

    Advice.wrap(state.interaction.advice_table, command, execute).(state)
  end

  @doc "Checks whether two captures name the same offer, focus occurrence and keymap."
  @spec same_scope?(captured() | nil, shortcut()) :: boolean()
  def same_scope?(%{witness: witness, revision: revision}, %{witness: witness, revision: revision})
      when witness != nil,
      do: true

  def same_scope?(_key_capture, _help_capture), do: false

  @doc "Checks that a displayed Help or key capture still names the focused offer and keymap."
  @spec current?(State.t(), shortcut()) :: boolean()
  def current?(state, %{witness: witness, revision: revision}) when witness != nil do
    match?({_, _, _, ^witness}, focused_scope(state)) and
      Active.routing_revision(state.interaction.keymap_server) == {:ok, revision}
  end

  def current?(_state, _captured), do: false

  @spec put_prefix(State.t(), prefix() | nil) :: State.t()
  defp put_prefix(%{interaction: %{extension_shortcut_prefix: prefix}} = state, prefix), do: state

  defp put_prefix(state, prefix),
    do: %{
      state
      | interaction: Interaction.put_extension_shortcut_prefix(state.interaction, prefix)
    }
end
