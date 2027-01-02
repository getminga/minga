defmodule MingaEditor.Extension.NativeFocus do
  @moduledoc "Tracks the exact native extension surface selected independently of its frame acknowledgement."

  alias Minga.Extension.Publication
  alias Minga.Keymap.ExtensionShortcuts
  alias MingaEditor.Extension.PanelOffers
  alias MingaEditor.Extension.Sidebar.Offers, as: SidebarOffers
  alias MingaEditor.Extension.Sidebar.View
  alias MingaEditor.FocusOwner
  alias MingaEditor.Input.CUA.SpaceLeader
  alias MingaEditor.Shell.Traditional.{SessionsSidebarWorkflow, SidebarWorkflow}
  alias MingaEditor.State

  @type surface :: :card | :rail
  @type occurrence :: {surface(), pos_integer(), reference()}
  @typep frame_id :: {non_neg_integer(), non_neg_integer()}
  @type scope :: {Publication.source(), ExtensionShortcuts.scope(), String.t()}
  @type in_flight :: {frame_id(), reference(), scope() | nil}
  @typep outside_owner :: :document | :legacy
  @type selection ::
          nil
          | {occurrence(), in_flight() | nil}
          | {:outside, outside_owner(), occurrence() | nil, reference()}
          | {:covered_rail, occurrence(), boolean(), reference()}
  @type space_owner :: :blocked | occurrence() | reference() | nil
  @type witness ::
          {:panel, PanelOffers.keyboard_witness()} | {:sidebar, SidebarOffers.keyboard_witness()}

  @doc "Reads routing classification from the exact Port-admitted frame, not queued output."
  @spec in_flight(PanelOffers.frame_binding(), frame_id(), surface(), pos_integer()) ::
          in_flight() | nil
  def in_flight({:extension_offers, panels, _}, frame_id, :card, offer),
    do: in_flight(panels, frame_id, :card, offer)

  def in_flight({:extension_offers, panels, {:pair, _, _} = pair}, frame_id, :rail, offer),
    do:
      in_flight(
        {:extension_offers, panels, SidebarOffers.lookup(pair, offer)},
        frame_id,
        :rail,
        offer
      )

  def in_flight({{epoch, _}, offers}, frame_id, :card, offer) do
    case PanelOffers.shortcut_scope(Map.get(offers, offer)) do
      nil -> nil
      scope -> {frame_id, epoch, scope}
    end
  end

  def in_flight(
        {:extension_offers, _,
         %{provider: :extension, offer: offer, slot: %{origin: %{host: %{epoch: epoch}}}} = rail},
        frame_id,
        :rail,
        offer
      ),
      do: {frame_id, epoch, SidebarOffers.shortcut_scope(rail)}

  def in_flight(_binding, _frame_id, _surface, _offer), do: nil

  @doc "Installs an observed focus edge before any durable input can drain."
  @spec observe(State.t(), surface(), :enter | :leave, pos_integer(), in_flight() | nil) ::
          State.t()
  def observe(state, surface, edge, offer, pending \\ nil)

  def observe(
        %{
          extension_surfaces: %{native_focus: {:covered_rail, {:rail, offer, _} = focus, true, _}}
        } =
          state,
        :rail,
        :leave,
        offer,
        _pending
      ),
      do: cover_rail(state, focus, false)

  def observe(
        %{extension_surfaces: %{native_focus: {:covered_rail, _, _, _}}} = state,
        _surface,
        _edge,
        _offer,
        _pending
      ),
      do: state

  def observe(
        %{extension_surfaces: %{native_focus: {{surface, offer, _}, _}}} = state,
        surface,
        :enter,
        offer,
        _pending
      ),
      do: state

  # An enter for the same native offer is not a new occurrence without a leave.
  def observe(
        %{extension_surfaces: %{native_focus: {:outside, _, {surface, offer, _}, _}}} = state,
        surface,
        :enter,
        offer,
        _pending
      ),
      do: state

  def observe(state, surface, :enter, offer, pending) do
    epoch = state.extension_surfaces.panel_publication.epoch
    pending = if match?({_, ^epoch, _}, pending), do: pending

    if admitted_enter?(state, surface, offer, pending) do
      focus = {surface, offer, make_ref()}

      if FocusOwner.exclusive_modal(state) == :none do
        state
        |> transition({focus, pending})
        |> select_native_rail(surface, offer)
      else
        outside(state, :document, focus)
      end
    else
      state
    end
  end

  def observe(
        %{extension_surfaces: %{native_focus: {{surface, offer, _}, _}}} = state,
        surface,
        :leave,
        offer,
        _pending
      ),
      do: outside(state, :document, nil)

  def observe(
        %{extension_surfaces: %{native_focus: {:outside, owner, {surface, offer, _}, _}}} = state,
        surface,
        :leave,
        offer,
        _pending
      ),
      do: outside(state, owner, nil)

  def observe(state, _surface, :leave, _offer, _pending), do: state

  @spec admitted_enter?(State.t(), surface(), pos_integer(), in_flight() | nil) :: boolean()
  defp admitted_enter?(_state, :card, _offer, _pending), do: true

  defp admitted_enter?(state, :rail, offer, nil) do
    View.by_offer(state.extension_surfaces.sidebar_view, offer) != nil and
      SidebarOffers.extension_offer?(state, offer)
  end

  defp admitted_enter?(_state, :rail, _offer, {_, _, _}), do: true

  @spec select_native_rail(State.t(), surface(), pos_integer()) :: State.t()
  defp select_native_rail(state, :rail, offer) do
    case View.by_offer(state.extension_surfaces.sidebar_view, offer) do
      %{entry: %{id: id}} ->
        state
        |> SidebarWorkflow.apply_selection(id)
        |> SessionsSidebarWorkflow.sidebar_focused(id)
        |> View.capture()

      nil ->
        state
    end
  end

  defp select_native_rail(state, :card, _offer), do: state

  @doc "Retires native focus and any held Space from the previous connection."
  @spec reset(State.t()) :: State.t()
  def reset(state), do: outside(state, :legacy, nil)

  @spec outside(State.t(), outside_owner(), occurrence() | nil) :: State.t()
  defp outside(state, owner, reported),
    do: transition(state, {:outside, owner, reported, make_ref()})

  @spec transition(State.t(), selection()) :: State.t()
  defp transition(state, selection),
    do: state |> SpaceLeader.clear_held_space() |> State.install_native_focus(selection)

  @doc "Retires classification after the matching flight settles or the transport resets."
  @spec retire_in_flight(State.t(), frame_id() | :reset) :: State.t()
  def retire_in_flight(
        %{extension_surfaces: %{native_focus: {focus, {frame_id, _, _}}}} = state,
        retired
      )
      when retired == frame_id or retired == :reset,
      do: State.install_native_focus(state, {focus, nil})

  def retire_in_flight(state, _retired), do: state

  @doc "Retires rail focus when an acknowledged frame replaces its provider with Sessions or no rail."
  @spec retire_removed_rail(State.t()) :: State.t()
  def retire_removed_rail(state) do
    case occurrence(state) do
      {:rail, offer, _} = focus ->
        if SidebarOffers.extension_offer?(state, offer),
          do: state,
          else: outside(state, :document, focus)

      _not_rail ->
        state
    end
  end

  @doc "Suspends rail keyboard authority while an exclusive surface is open."
  @spec interrupt(State.t()) :: State.t()
  def interrupt(%{extension_surfaces: %{native_focus: {{:rail, _, _} = focus, _}}} = state),
    do: cover_rail(state, focus, true)

  def interrupt(%{extension_surfaces: %{native_focus: {{:card, _, _} = focus, _}}} = state),
    do: outside(state, :document, focus)

  def interrupt(state), do: state

  @spec cover_rail(State.t(), occurrence(), boolean()) :: State.t()
  defp cover_rail(state, focus, reported?),
    do: transition(state, {:covered_rail, focus, reported?, make_ref()})

  @doc "Requests fresh native focus only for the still-selected rail that the modal covered."
  @spec restore_covered_rail(State.t()) :: State.t()
  def restore_covered_rail(
        %{extension_surfaces: %{native_focus: {:covered_rail, {:rail, offer, lineage}, _, _}}} =
          state
      ) do
    with %{selected: key, slot: %{key: key}} <-
           View.by_offer(state.extension_surfaces.sidebar_view, offer),
         {^key, _, _, ^offer} <- SidebarOffers.native_keyboard_witness(state, offer, lineage) do
      outside(state, :legacy, nil)
    else
      _retired -> outside(state, :document, nil)
    end
  end

  def restore_covered_rail(state), do: state

  @doc "Returns the native occurrence independently of its display status."
  @spec occurrence(State.t()) :: occurrence() | nil
  def occurrence(%{extension_surfaces: %{native_focus: {focus, _}}}), do: focus
  def occurrence(_state), do: nil

  @doc "Seals a Space Begin to the current native-focus edge, or blocks an unhanded-off press."
  @spec space_owner(State.t()) :: space_owner()
  def space_owner(%{extension_surfaces: %{native_focus: {focus, _}}} = state) do
    if FocusOwner.exclusive_modal(state) == :none, do: focus, else: :blocked
  end

  def space_owner(%{extension_surfaces: %{native_focus: {:covered_rail, _, true, _}}}),
    do: :blocked

  def space_owner(%{extension_surfaces: %{native_focus: {:covered_rail, _, false, stamp}}}),
    do: stamp

  def space_owner(%{extension_surfaces: %{native_focus: {:outside, _, nil, stamp}}}), do: stamp
  def space_owner(%{extension_surfaces: %{native_focus: {:outside, _, _, _}}}), do: :blocked
  def space_owner(_state), do: nil

  @doc "Whether the native sender still reports an extension rail, regardless of Editor authority."
  @spec rail_reported?(State.t()) :: boolean()
  def rail_reported?(%{extension_surfaces: %{native_focus: {{:rail, _, _}, _}}}), do: true

  def rail_reported?(%{extension_surfaces: %{native_focus: {:outside, _, {:rail, _, _}, _}}}),
    do: true

  def rail_reported?(%{extension_surfaces: %{native_focus: {:covered_rail, _, reported?, _}}}),
    do: reported?

  def rail_reported?(_state), do: false

  @doc "Tests the exact displayed extension surface independently of its action authority."
  @spec focused?(State.t(), surface(), pos_integer() | nil) :: boolean()
  def focused?(state, surface, offer), do: match?({^surface, ^offer, _}, occurrence(state))

  @doc "Projects a rail's focus from the native selection and the host's fallback selection."
  @spec rail_focused?(selection(), pos_integer(), boolean()) :: boolean()
  def rail_focused?({{:rail, offer, _}, _}, offer, _fallback), do: true

  def rail_focused?(selection, _offer, fallback),
    do: fallback and legacy_rail_selection?(selection)

  @doc "Allows host-directed rail selection only when it has not been superseded by native focus."
  @spec legacy_rail?(State.t()) :: boolean()
  def legacy_rail?(%{extension_surfaces: %{native_focus: selection}}),
    do: legacy_rail_selection?(selection)

  def legacy_rail?(_state), do: false

  @spec legacy_rail_selection?(selection()) :: boolean()
  defp legacy_rail_selection?(nil), do: true
  defp legacy_rail_selection?({:outside, :legacy, _, _}), do: true
  defp legacy_rail_selection?(_selection), do: false

  @doc "Distinguishes a return to the document from an independent host-directed rail selection."
  @spec returned_to_document?(State.t()) :: boolean()
  def returned_to_document?(state),
    do: match?({:outside, :document, _, _}, state.extension_surfaces.native_focus)

  @doc "Returns the extension rail that actually owns keyboard selection."
  @spec selected_rail_key(State.t()) :: Publication.key() | nil
  def selected_rail_key(%State{extension_surfaces: %{sidebar_view: view}} = state) do
    cond do
      legacy_rail?(state) -> view.selected
      view.peer && focused?(state, :rail, view.peer.offer) -> view.peer.slot.key
      focused?(state, :rail, view.offer) -> view.slot.key
      true -> nil
    end
  end

  @doc "Applies an explicit host selection without retaining authority on a different rail."
  @spec select_legacy_rail(State.t(), String.t() | nil) :: State.t()
  def select_legacy_rail(state, id) do
    case state.extension_surfaces.native_focus do
      {{:rail, _, _} = focus, _} ->
        choose_rail(state, id, focus, focus)

      {:covered_rail, {:rail, _, _} = focus, _, _} ->
        choose_rail(state, id, focus, nil)

      {:outside, :document, reported, _} when is_binary(id) ->
        outside(state, :legacy, reported)

      _other ->
        state
    end
  end

  @spec choose_rail(State.t(), String.t() | nil, occurrence(), occurrence() | nil) :: State.t()
  defp choose_rail(state, id, {:rail, offer, _}, reported) do
    case View.by_offer(state.extension_surfaces.sidebar_view, offer) do
      %{entry: %{id: ^id}} -> state
      _other when is_nil(id) -> outside(state, :document, reported)
      _other -> outside(state, :legacy, reported)
    end
  end

  @doc "Returns the selected scope, with a witness only for a live acknowledged offer."
  @spec keyboard_scope(State.t()) :: {scope(), witness() | nil} | :unbound | :legacy
  def keyboard_scope(%{extension_surfaces: %{native_focus: nil}}), do: :legacy

  def keyboard_scope(%{extension_surfaces: %{native_focus: {:outside, :legacy, _, _}}}),
    do: :legacy

  def keyboard_scope(%{extension_surfaces: %{native_focus: {:outside, :document, _, _}}}),
    do: :unbound

  def keyboard_scope(%{extension_surfaces: %{native_focus: {:covered_rail, _, _, _}}}),
    do: :unbound

  def keyboard_scope(%{extension_surfaces: %{native_focus: {focus, pending}}} = state) do
    if FocusOwner.exclusive_modal(state) == :none do
      case acknowledged_scope(state, focus) do
        nil -> classify_pending(pending)
        scope -> scope
      end
    else
      :unbound
    end
  end

  @spec classify_pending(in_flight() | nil) :: {scope(), nil} | :unbound
  defp classify_pending({_, _, scope}) when scope != nil, do: {scope, nil}
  defp classify_pending(_pending), do: :unbound

  @spec acknowledged_scope(State.t(), occurrence()) :: {scope(), witness() | nil} | nil
  defp acknowledged_scope(state, {:card, offer, lineage}) do
    case PanelOffers.keyboard_scope(state, offer, lineage) do
      nil -> nil
      {scope, witness} -> {scope, if(witness, do: {:panel, witness})}
    end
  end

  defp acknowledged_scope(state, {:rail, offer, lineage}) do
    target = SidebarOffers.lookup(state.extension_surfaces.displayed_sidebar_offer, offer)

    with %{offer: ^offer} <- target,
         scope when scope != nil <- SidebarOffers.shortcut_scope(target) do
      witness = SidebarOffers.native_keyboard_witness(state, offer, lineage)
      {scope, if(witness, do: {:sidebar, witness})}
    else
      _not_rail -> nil
    end
  end

  @doc "Captures a native Escape only from an acknowledged, still-live extension surface."
  @spec capture_escape(State.t()) :: occurrence() | nil
  def capture_escape(state) do
    case occurrence(state) do
      {:rail, offer, lineage} = focus ->
        if SidebarOffers.native_keyboard_witness(state, offer, lineage), do: focus

      {:card, _, _} = focus ->
        case keyboard_scope(state) do
          {_, witness} when witness != nil -> focus
          _unavailable -> nil
        end

      nil ->
        nil
    end
  end

  @doc "Releases only the occurrence captured for an idle Escape, without closing its surface."
  @spec release(State.t(), occurrence()) :: State.t()
  def release(state, occurrence) do
    if capture_escape(state) == occurrence,
      do: outside(state, :document, occurrence),
      else: state
  end
end
