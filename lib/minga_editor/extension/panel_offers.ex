defmodule MingaEditor.Extension.PanelOffers do
  @moduledoc "Editor authority for actions presented by the panel projection captured in a frame."

  alias Minga.Command
  alias Minga.Extension.{CallbackInvoker, CodeLease, InvocationContext, Publication}
  alias Minga.RenderModel.UI.{Action, AgentChat}
  alias Minga.RenderModel.UI.ExtensionPanel.Panel, as: PanelModel
  alias Minga.RenderModel.UI.PopoverCard.Action, as: CardAction
  alias MingaEditor.Agent.SemanticUI.Registry
  alias MingaEditor.{Commands, State}
  alias MingaEditor.SidebarCapacity
  alias MingaEditor.Extension.AsyncJob
  alias MingaEditor.Extension.NativeFocus
  alias MingaEditor.Extension.Sidebar.Offers, as: SidebarOffers

  defstruct version: nil, slots: %{}, by_offer: %{}, cards: [], transcript: nil

  @typep command ::
           {:registered, atom(), {Command.t(), Command.Registry.registration_id()}}
           | {:intrinsic, {:select_register, String.t()}}
  @typep offered_action :: {Action.t(), command() | nil}

  @type target :: %{
          key: Publication.key(),
          revision: reference(),
          origin: Publication.origin(),
          handler: tuple() | nil,
          actions: %{String.t() => offered_action()},
          title: String.t() | nil
        }
  @type card :: %{
          optional(:focused?) => boolean(),
          card_id: pos_integer(),
          offer: pos_integer(),
          panel: PanelModel.t(),
          actions: [CardAction.t()]
        }
  @typep transcript :: {Publication.version(), [AgentChat.message()]} | nil
  @type t :: %__MODULE__{
          version: Publication.version() | nil,
          slots: %{pos_integer() => {reference(), card()}},
          by_offer: %{pos_integer() => target()},
          cards: [card()],
          transcript: transcript()
        }

  @spec capture(State.t()) :: State.t()
  def capture(
        %State{extension_surfaces: %{panel_offers: offers, panel_publication: host}} = state
      ) do
    with {panel_version, transcript_version} <- Publication.semantic_versions(host),
         {:ok, panels} <- read_panels(host, panel_version, offers.version),
         {:ok, transcript} <-
           read_transcript(
             host,
             selected_transcript(state, transcript_version),
             offers.transcript
           ) do
      install_capture(state, offers, panels, transcript)
    else
      # A writer changed a selected row after the head read. Keep the last
      # coherent capture; that writer's notification schedules the next one.
      _ -> state
    end
  end

  @spec install_capture(
          State.t(),
          t(),
          :unchanged | {Publication.version(), [Publication.slot()]},
          transcript()
        ) :: State.t()
  defp install_capture(state, %{transcript: transcript}, :unchanged, transcript), do: state

  defp install_capture(state, offers, :unchanged, transcript),
    do: State.install_panel_offers(state, %{offers | transcript: transcript})

  defp install_capture(state, offers, visible, transcript) do
    offers = rebind(offers, visible, state.interaction.command_registry)
    State.install_panel_offers(state, %{offers | transcript: transcript})
  end

  @spec read_panels(Publication.t(), Publication.version(), Publication.version() | nil) ::
          {:ok, :unchanged | {Publication.version(), [Publication.slot()]}} | :stale
  defp read_panels(_host, version, version), do: {:ok, :unchanged}

  defp read_panels(host, version, _previous) do
    case Publication.visible_panels(host) do
      {^version, _} = panels -> {:ok, panels}
      _ -> :stale
    end
  end

  @spec selected_transcript(State.t(), Publication.version()) :: Publication.version() | nil
  defp selected_transcript(%State{workspace: %{windows: %{map: windows}}}, version) do
    if Enum.any?(windows, fn {_, window} -> match?({:agent_chat, _}, window.content) end),
      do: version
  end

  @spec read_transcript(Publication.t(), Publication.version() | nil, transcript()) ::
          {:ok, transcript()} | :stale
  defp read_transcript(_host, nil, _previous), do: {:ok, nil}
  defp read_transcript(_host, version, {version, _} = previous), do: {:ok, previous}

  defp read_transcript(host, version, _previous) do
    case Publication.transcript(host) do
      {^version, _} = transcript -> {:ok, transcript}
      _ -> :stale
    end
  end

  @spec transcript(State.t()) :: {Publication.version() | nil, [AgentChat.message()]}
  def transcript(%State{extension_surfaces: %{panel_offers: %{transcript: nil}}}), do: {nil, []}
  def transcript(%State{extension_surfaces: %{panel_offers: offers}}), do: offers.transcript

  @spec cards(State.t()) :: [card()]
  def cards(%State{extension_surfaces: surfaces} = state) do
    case NativeFocus.occurrence(state) do
      {:card, offer, _} ->
        Enum.map(surfaces.panel_offers.cards, fn
          %{offer: ^offer} = card -> Map.put(card, :focused?, true)
          card -> card
        end)

      _unfocused ->
        surfaces.panel_offers.cards
    end
  end

  @typep panel_binding :: {Publication.version(), %{pos_integer() => target()}} | nil
  @type frame_binding ::
          panel_binding()
          | {:sidebar_layout, SidebarCapacity.context(), frame_binding()}
          | {:extension_offers, panel_binding(), SidebarOffers.target()}
  @type wire_action ::
          {:simple, pos_integer(), String.t(), non_neg_integer()}
          | {:payload, pos_integer(), String.t(), non_neg_integer(), non_neg_integer(),
             String.t()}

  @spec frame_binding(State.t()) :: frame_binding()
  def frame_binding(%State{extension_surfaces: %{panel_offers: %{by_offer: offers}}})
      when map_size(offers) == 0,
      do: nil

  def frame_binding(%State{extension_surfaces: %{panel_offers: offers}}),
    do: {offers.version, offers.by_offer}

  @doc "Combines the extension offers prepared in one immutable frame."
  @spec frame_binding(State.t(), SidebarOffers.target() | nil) ::
          frame_binding()
  def frame_binding(state, nil), do: SidebarCapacity.wrap(state, frame_binding(state))

  def frame_binding(state, sidebar),
    do: SidebarCapacity.wrap(state, {:extension_offers, frame_binding(state), sidebar})

  @doc "Attaches the Sessions controls and logical rows from the actual projected list."
  @spec with_sessions_binding(frame_binding(), [Minga.RenderModel.UI.StructuredList.t()] | nil) ::
          frame_binding()
  def with_sessions_binding({:sidebar_layout, context, binding}, lists),
    do: {:sidebar_layout, context, with_sessions_binding(binding, lists)}

  def with_sessions_binding(
        {:extension_offers, panels, %{slot: %{value: %{placement: :right}}} = right} = binding,
        lists
      ) do
    case with_sessions_binding(panels, lists) do
      {:extension_offers, _, stock} -> {:extension_offers, panels, {:pair, stock, right}}
      _other -> binding
    end
  end

  def with_sessions_binding({:extension_offers, _, _} = binding, _lists), do: binding

  def with_sessions_binding(binding, lists) do
    case Enum.find_value(lists || [], fn %{native_binding: binding} -> binding end) do
      %{provider: :sessions} = sidebar -> {:extension_offers, binding, sidebar}
      nil -> binding
    end
  end

  @type binding_version ::
          {:sidebar_layout, SidebarCapacity.context(), binding_version()}
          | {:pair, binding_version(), binding_version()}
          | Publication.version()
          | {:extension_offers, Publication.version() | nil, pos_integer(), reference()}
          | nil

  @spec binding_version(frame_binding()) :: binding_version()
  def binding_version(nil), do: nil

  def binding_version({:sidebar_layout, context, binding}),
    do: {:sidebar_layout, context, binding_version(binding)}

  def binding_version({:extension_offers, panels, {:pair, left, right}}),
    do:
      {:pair, binding_version({:extension_offers, panels, left}),
       binding_version({:extension_offers, nil, right})}

  def binding_version({:extension_offers, panels, %{offer: offer, slot: %{value: value}}}),
    do: {:extension_offers, binding_version(panels), offer, value.revision}

  def binding_version(
        {:extension_offers, panels, %{provider: :sessions, offer: offer, revision: revision}}
      ),
      do: {:extension_offers, binding_version(panels), offer, revision}

  def binding_version({version, _offers}), do: version

  @spec frame_applied(State.t(), frame_binding()) :: State.t()
  def frame_applied(
        %{extension_surfaces: %{sidebar_view: %{layout: %{context: context}}}} = state,
        {:sidebar_layout, context, binding}
      ),
      do: state |> SidebarCapacity.acknowledge(context) |> frame_applied(binding)

  def frame_applied(
        %State{extension_surfaces: %{panel_publication: host}} = state,
        {:extension_offers, panels, {:pair, left, %{slot: %{origin: %{host: host}}} = right}}
      ) do
    case left do
      %{provider: :sessions} ->
        stock = SidebarOffers.retain_filter_alias(state, left)

        state
        |> frame_applied(panels)
        |> State.install_displayed_sidebar_offer({:pair, stock, right})

      %{slot: %{origin: %{host: ^host}}} ->
        state
        |> frame_applied(panels)
        |> State.install_displayed_sidebar_offer({:pair, left, right})

      _retired ->
        state
    end
  end

  def frame_applied(
        %State{extension_surfaces: %{panel_publication: host}} = state,
        {:extension_offers, panels, %{slot: %{origin: %{host: host}}} = sidebar}
      ) do
    state |> frame_applied(panels) |> State.install_displayed_sidebar_offer(sidebar)
  end

  def frame_applied(
        %State{} = state,
        {:extension_offers, panels, %{provider: :sessions} = sidebar}
      ) do
    sidebar = SidebarOffers.retain_filter_alias(state, sidebar)
    state |> frame_applied(panels) |> State.install_displayed_sidebar_offer(sidebar)
  end

  def frame_applied(
        %State{extension_surfaces: %{panel_publication: %{epoch: epoch}}} = state,
        {{epoch, _}, offers}
      ) do
    state
    |> State.install_displayed_panel_offers(offers)
    |> State.install_displayed_sidebar_offer(nil)
  end

  def frame_applied(%State{} = state, nil),
    do:
      state
      |> State.install_displayed_panel_offers(%{})
      |> State.install_displayed_sidebar_offer(nil)

  def frame_applied(state, _retired), do: state

  @type keyboard_witness :: {Publication.key(), reference(), pos_integer(), reference()}

  @doc "Returns a scope for the exact displayed card; only a still-live publication grants a witness."
  @spec keyboard_scope(State.t(), pos_integer(), reference()) ::
          {NativeFocus.scope(), keyboard_witness() | nil} | nil
  def keyboard_scope(%State{extension_surfaces: surfaces}, offer, lineage) do
    with %{key: key, revision: revision, origin: origin} = target <-
           Map.get(surfaces.displayed_panel_offers, offer),
         scope when scope != nil <- shortcut_scope(target) do
      witness =
        if surfaces.panel_publication == origin.host and
             Publication.current?(origin.host, key, revision),
           do: {key, revision, offer, lineage}

      {scope, witness}
    else
      _unoffered -> nil
    end
  end

  @doc "Names a card's declared scope without granting action authority."
  @spec shortcut_scope(target() | nil) :: NativeFocus.scope() | nil
  def shortcut_scope(%{key: {{:extension, _} = source, _, kind, id}, title: title}) do
    case keyboard_scope_id(kind, id) do
      nil -> nil
      scope -> {source, scope, title}
    end
  end

  def shortcut_scope(_target), do: nil

  @spec keyboard_scope_id(term(), term()) :: Minga.Keymap.ExtensionShortcuts.scope() | nil
  defp keyboard_scope_id(:panel, id) when is_binary(id), do: {:panel, id}
  defp keyboard_scope_id({:semantic, :panel}, id) when is_binary(id), do: {:semantic_panel, id}
  defp keyboard_scope_id(_other, _id), do: nil

  @doc "Invokes the same displayed plain action as a pointer, only while its focus is current."
  @spec dispatch_key(State.t(), keyboard_witness(), String.t()) :: State.t()
  def dispatch_key(state, {_key, _revision, offer, _lineage} = witness, action) do
    case NativeFocus.keyboard_scope(state) do
      {_, {:panel, ^witness}} -> dispatch(state, {:simple, offer, action, 0})
      _stale -> state
    end
  end

  @spec offered?(State.t(), wire_action()) :: boolean()
  def offered?(state, event), do: match?({:ok, _, _, _, _}, displayed_action(state, event))

  @spec dispatch(State.t(), wire_action()) :: State.t()
  def dispatch(%State{} = state, event) do
    case displayed_action(state, event) do
      {:ok, target, action, command, row} ->
        context = %{
          row_id: row,
          payload: action.payload,
          contribution_id: contribution_id(target)
        }

        context =
          case action.native_input do
            :simple -> context
            declared -> Map.put(context, :native_input, declared)
          end

        dispatch_target(state, target, action, command, context)

      :error ->
        state
    end
  end

  @spec displayed_action(State.t(), wire_action()) ::
          {:ok, target(), Action.t(), command() | nil, non_neg_integer()} | :error
  defp displayed_action(state, event) do
    with {:ok, offer, id, input, row} <- declared_input(event),
         %{actions: %{^id => {%Action{native_input: ^input} = action, command}}} = target <-
           Map.get(state.extension_surfaces.displayed_panel_offers, offer) do
      {:ok, target, action, command, row}
    else
      _unoffered -> :error
    end
  end

  @spec declared_input(wire_action()) ::
          {:ok, pos_integer(), String.t(), Action.native_input(), non_neg_integer()} | :error
  defp declared_input({:simple, offer, id, 0}), do: {:ok, offer, id, :simple, 0}

  defp declared_input({:payload, offer, id, row, aux, payload}),
    do: {:ok, offer, id, {:payload, row, aux, payload}, row}

  defp declared_input(_event), do: :error

  @spec dispatch_bound(State.t(), Publication.slot(), Action.t(), map()) :: State.t()
  def dispatch_bound(state, slot, action, context) do
    target = target(slot, %{})

    case bind_action(action, slot, state.interaction.command_registry) do
      {action, command} ->
        dispatch_target(
          state,
          target,
          action,
          command,
          context
          |> Map.put_new(:payload, action.payload)
          |> Map.put(:contribution_id, contribution_id(target))
        )

      nil ->
        state
    end
  end

  @spec dispatch_target(State.t(), target(), Action.t(), command() | nil, map()) :: State.t()
  defp dispatch_target(state, target, action, command, context) do
    host = state.extension_surfaces.panel_publication
    binding = {target.key, target.revision}

    if host == target.origin.host and Publication.current?(host, target.key, target.revision) do
      registration =
        case command do
          {:registered, name, {_command, id}} -> {state.interaction.command_registry, name, id}
          _ -> nil
        end

      InvocationContext.with_panel({target.origin, binding}, {:action, registration}, fn ->
        invoke(state, target, action, command, context)
      end)
    else
      state
    end
  end

  @spec contribution_id(target()) :: term()
  defp contribution_id(target), do: elem(target.key, 3)

  @spec rebind(
          t(),
          {Publication.version(), [Publication.slot()]},
          Command.Registry.server()
        ) ::
          t()
  defp rebind(offers, {version, visible}, registry) do
    {slots, by_offer, cards} =
      Enum.reduce(visible, {%{}, %{}, []}, fn slot, {slots, by_offer, cards} ->
        card_id = slot.card_id

        case offers.slots do
          %{^card_id => {revision, card}} when revision == slot.revision ->
            prior = Map.fetch!(offers.by_offer, card.offer)

            {Map.put(slots, slot.card_id, {revision, card}), Map.put(by_offer, card.offer, prior),
             [card | cards]}

          _ ->
            {card, offered} = project(slot, registry)

            {Map.put(slots, slot.card_id, {slot.revision, card}),
             Map.put(by_offer, card.offer, offered), [card | cards]}
        end
      end)

    %{offers | version: version, slots: slots, by_offer: by_offer, cards: Enum.reverse(cards)}
  end

  @spec project(Publication.slot(), Command.Registry.server()) :: {card(), target()}
  defp project(slot, registry) do
    {presented, offered} =
      Enum.map_reduce(slot.value.actions, %{}, fn action, offered ->
        case bind_action(action, slot, registry) do
          nil ->
            {%CardAction{action_id: "", label: action.label, tone: tone(action.kind)}, offered}

          bound ->
            {%CardAction{
               action_id: action.id,
               label: action.label,
               tone: tone(action.kind),
               native_input: action.native_input
             }, Map.put(offered, action.id, bound)}
        end
      end)

    panel =
      case slot.key do
        {_, _, :panel, _} -> slot.value.panel
        {_, _, {:semantic, _}, _} -> Registry.panel(slot.value)
      end

    card = %{
      card_id: slot.card_id,
      offer: Publication.next_wire_id(),
      panel: panel,
      actions: presented
    }

    {card, target(slot, offered, panel.title)}
  end

  @spec bind_action(Action.t(), Publication.slot(), Command.Registry.server()) ::
          offered_action() | nil
  defp bind_action(%Action{enabled?: false}, _slot, _registry), do: nil
  defp bind_action(%Action{editor_action: nil} = action, _slot, _registry), do: {action, nil}

  defp bind_action(%Action{editor_action: name} = action, slot, registry) when is_atom(name) do
    %{origin: origin, command_bindings: bindings} = slot

    case Command.Registry.lookup_owned(registry, name) do
      {:ok, {:extension, _} = source, command, id}
      when source == origin.source and is_reference(origin.activation) ->
        {action, {:registered, name, {command, id}}}

      {:ok, {:extension, _}, _command, _id} ->
        nil

      {:ok, _source, command, id}
      when is_nil(bindings) or :erlang.map_get(name, bindings) == id ->
        {action, {:registered, name, {command, id}}}

      _unbound ->
        nil
    end
  end

  defp bind_action(
         %Action{editor_action: {:select_register, register} = command} = action,
         _slot,
         _registry
       )
       when is_binary(register),
       do: {action, {:intrinsic, command}}

  defp bind_action(_action, _slot, _registry), do: nil

  @spec target(Publication.slot(), %{String.t() => offered_action()}, String.t() | nil) ::
          target()
  defp target(slot, actions, title \\ nil) do
    %{
      key: slot.key,
      revision: slot.revision,
      origin: slot.origin,
      handler: slot.value.action_handler,
      actions: actions,
      title: title
    }
  end

  @spec tone(Action.kind()) :: Minga.RenderModel.UI.PopoverCard.tone()
  defp tone(:primary), do: :accent
  defp tone(:destructive), do: :error
  defp tone(_), do: :none

  @spec invoke(State.t(), target(), Action.t(), command() | nil, map()) :: State.t()
  defp invoke(state, %{origin: %{activation: :core}}, _action, command, _context) do
    if command, do: execute_command(state, command), else: state
  end

  defp invoke(state, %{origin: origin, key: key, revision: revision}, _action, command, _context)
       when command != nil do
    case CodeLease.admit_callback(origin.source, origin.module, :panel_action,
           activation: origin.activation,
           server: origin.admission
         ) do
      {:ok, lease} ->
        try do
          if Publication.current?(origin.host, key, revision) do
            InvocationContext.with_publication(origin.source, origin, fn ->
              execute_command(state, command)
            end)
          else
            state
          end
        after
          CodeLease.release(lease)
        end

      {:error, _} ->
        state
    end
  end

  defp invoke(state, %{origin: origin, handler: handler}, action, nil, context)
       when is_tuple(handler) do
    {module, function, extra} =
      case handler do
        {module, function} -> {module, function, []}
        {module, function, extra} -> {module, function, extra}
      end

    case CallbackInvoker.invoke_in_activation(
           origin.source,
           origin.activation,
           module,
           function,
           [state, action.id, context | extra],
           :panel_action,
           origin.admission
         ) do
      {:ok, %State{} = result} ->
        result

      {:ok, {:ok, proposal} = returned} ->
        case AsyncJob.cast(proposal) do
          {:ok, job} ->
            AsyncJob.submit(state, origin.source, job)

          :error ->
            _ = CallbackInvoker.invalid_return(origin.source, module, function, returned)
            state
        end

      {:ok, other} ->
        _ = CallbackInvoker.invalid_return(origin.source, module, function, other)
        state

      {:error, _} ->
        state
    end
  end

  defp invoke(state, _target, _action, _command, _context), do: state

  @spec execute_command(State.t(), command()) :: State.t()
  defp execute_command(state, {:registered, name, command}),
    do: command_state(Commands.execute_offered(state, name, command))

  defp execute_command(state, {:intrinsic, command}),
    do: command_state(Commands.execute(state, command))

  @spec command_state(State.t() | {State.t(), term()}) :: State.t()
  defp command_state({%State{} = state, _}), do: state
  defp command_state(%State{} = state), do: state
end
