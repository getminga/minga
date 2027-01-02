defmodule MingaEditor.Extension.Sidebar.View do
  @moduledoc "Pins both rail presentations at one publication head. The selected rail leads for keyboard routing."

  alias Minga.Extension.Publication
  alias MingaEditor.Extension.{NativeFocus, Sidebar}
  alias MingaEditor.Extension.Sidebar.{Entry, Offers}
  alias MingaEditor.Shell.Traditional.{SessionsSidebarWorkflow, SidebarWorkflow}
  alias MingaEditor.Sidebar.BuiltinSurfaces
  alias MingaEditor.SidebarCapacity
  alias MingaEditor.State

  defstruct [
    :head,
    :selected,
    :focus_lineage,
    :selection_marker,
    :slot,
    :entry,
    :offer,
    :offered,
    :peer,
    :layout,
    :left_selected,
    eligible_placements: %{},
    left_fitted?: true
  ]

  @type t :: %__MODULE__{
          head: Publication.sidebar_head() | nil,
          selected: Publication.key() | nil,
          focus_lineage: reference() | nil,
          selection_marker: {pos_integer(), boolean()} | nil,
          slot: Publication.slot() | nil,
          entry: Entry.t() | nil,
          offer: pos_integer() | nil,
          offered: Offers.extension_target() | nil,
          peer: t() | nil,
          layout: SidebarCapacity.t() | nil,
          left_selected: String.t() | nil,
          eligible_placements: %{Publication.key() => Entry.placement()},
          left_fitted?: boolean()
        }

  @spec edge(State.t(), Entry.placement()) :: t()
  def edge(state, placement), do: find(state, &(&1.entry.placement == placement))

  @spec by_id(State.t(), String.t()) :: t()
  def by_id(state, id), do: find(state, &(&1.entry.id == id))

  @spec by_offer(t(), pos_integer()) :: t() | nil
  def by_offer(%{offer: offer} = view, offer), do: view
  def by_offer(%{peer: %{offer: offer} = peer}, offer), do: peer
  def by_offer(_view, _offer), do: nil

  defp find(%{extension_surfaces: %{sidebar_view: view}}, predicate) do
    Enum.find([view, view.peer], %__MODULE__{}, &(&1 && &1.entry && predicate.(&1)))
  end

  @doc "Applies explicit requests once, retaining the other edge independently of keyboard selection."
  @spec capture(State.t()) :: State.t()
  def capture(%State{} = state) do
    state = SidebarCapacity.reconcile(state)
    prior = state.extension_surfaces.sidebar_view

    with {:ok, host} <- Publication.host(Sidebar.table_for(state)),
         {_, _, _} = head <- Publication.sidebar_head(host) do
      capture_host(state, prior, host, head, SidebarWorkflow.active_id(state))
    else
      _unavailable -> state
    end
  end

  @spec capture_host(
          State.t(),
          t(),
          Publication.t(),
          Publication.sidebar_head(),
          String.t() | nil
        ) ::
          State.t()
  defp capture_host(state, %{head: nil, layout: nil}, _host, {_, nil, nil}, nil), do: state

  defp capture_host(state, prior, host, {_, request, _} = head, active_id) do
    requested =
      if prior.head == nil or elem(prior.head, 1) != request,
        do: Sidebar.requested_slot(host, request)

    id = if requested, do: requested.value.id, else: active_id
    slots = candidates(state, host, prior, head)
    selected = selection(state, slots, id, requested)

    prior =
      if prior.head == head,
        do: prior,
        else: preserve_relocation_destination(state, prior, slots)

    left = prepare(state, slots, selected, :left, head, host, prior.left_selected)
    right = prepare(state, slots, selected, :right, head, host, nil)

    placements =
      if prior.head == head,
        do: prior.eligible_placements,
        else: Map.new(slots, &{&1.key, &1.value.placement})

    if Publication.sidebar_head(host) == head do
      state
      |> install_selection(requested, selected, id)
      |> install_layout(prior, left, right, placements)
    else
      state
    end
  end

  defp preserve_relocation_destination(state, prior, slots) do
    moved_left? =
      Enum.any?(slots, fn slot ->
        slot.value.placement == :left and prior.eligible_placements[slot.key] == :right
      end)

    if moved_left? do
      case left_candidate(state, edge(state, :left).entry, prior.left_selected) do
        %Entry{id: id} -> %{prior | left_selected: id}
        nil -> prior
      end
    else
      prior
    end
  end

  @spec install_layout(State.t(), t(), t(), t(), %{Publication.key() => Entry.placement()}) ::
          State.t()
  defp install_layout(state, prior, left, right, placements) do
    candidate = left_candidate(state, left.entry, prior.left_selected)
    left_selected = retain_left_selection(candidate, prior.left_selected)

    {left_fit, right_fit} =
      SidebarCapacity.fit(prior.layout, candidate != nil, right.selected != nil)

    left = if left_fit, do: present_left(left, candidate), else: defer(left)
    right = if right_fit, do: right, else: defer(right)

    state =
      if (left.offer != nil and edge(state, :left).offer == nil) or
           (prior.left_fitted? and not left_fit) do
        SessionsSidebarWorkflow.withdraw_offer(state)
      else
        state
      end

    state =
      case candidate do
        %Entry{id: "file_tree", focused?: focused?}
        when not left_fit and (prior.left_fitted? or focused?) ->
          MingaEditor.Commands.FileTree.defer(state)

        _other ->
          state
      end

    view = if right.selected, do: %{right | peer: left}, else: %{left | peer: right}

    State.install_sidebar_view(state, %{
      view
      | layout: prior.layout,
        left_selected: left_selected,
        eligible_placements: placements,
        left_fitted?: left_fit
    })
  end

  @spec retain_left_selection(Entry.t() | nil, String.t() | nil) :: String.t() | nil
  defp retain_left_selection(%Entry{id: id, focused?: true}, _prior), do: id
  defp retain_left_selection(%Entry{id: id}, id), do: id
  defp retain_left_selection(_candidate, _prior), do: nil

  defp candidates(state, _host, %{head: head}, head) do
    [edge(state, :left).slot, edge(state, :right).slot] |> Enum.reject(&is_nil/1)
  end

  defp candidates(_state, host, _prior, _head) do
    host
    |> Publication.sidebar_ids()
    |> Enum.map(&Publication.sidebar(host, &1))
    |> Enum.filter(&match?(%{value: %{visible?: true}}, &1))
    |> Enum.sort_by(&{&1.value.priority, &1.value.id})
  end

  defp selection(state, slots, id, requested) do
    slot = Enum.find(slots, &(&1.value.id == id))
    prior = by_id(state, id)

    cond do
      slot == nil ->
        nil

      prior.entry && prior.entry.placement != slot.value.placement ->
        nil

      requested != nil or prior.selected == nil ->
        slot

      prior.selected != slot.key or prior.slot.card_id != slot.card_id ->
        nil

      match?({_, false}, slot.value.focus_request) and
          slot.value.focus_request != prior.selection_marker ->
        nil

      true ->
        slot
    end
  end

  defp prepare(state, slots, selected, placement, head, host, retained_id) do
    prior = edge(state, placement)
    eligible = Enum.filter(slots, &(&1.value.placement == placement))
    retained = Enum.find(eligible, &(prior.slot && prior.slot.key == &1.key))

    slot =
      case selected do
        %{value: %{placement: ^placement}} -> selected
        _other -> fallback(placement, retained, eligible, retained_id)
      end

    if slot do
      focused = slot == selected
      advice = Publication.sidebar_replacement(host, :provider, slot.value.id) || slot.value.id
      {offer, target} = bind(prior, slot, advice)

      %__MODULE__{
        head: head,
        selected: if(focused, do: slot.key),
        selection_marker: if(focused, do: slot.value.focus_request),
        focus_lineage: if(focused, do: prior.focus_lineage || make_ref()),
        slot: slot,
        entry: Entry.set_focused(slot.value, focused),
        offer: offer,
        offered: target
      }
    else
      %__MODULE__{head: head}
    end
  end

  # The stock leading edge resolves by priority until a resident is selected.
  defp fallback(:left, %{value: %{id: id}} = retained, _eligible, id), do: retained
  defp fallback(:left, _retained, eligible, _id), do: List.first(eligible)
  defp fallback(:right, retained, eligible, _id), do: retained || List.first(eligible)

  defp defer(view) do
    entry = if view.entry, do: Entry.set_focused(view.entry, false)
    %{view | entry: entry, offer: nil, offered: nil, focus_lineage: nil}
  end

  defp present_left(view, %Entry{source: source}) when source != :builtin, do: view
  defp present_left(view, _candidate), do: %{view | offer: nil, offered: nil}

  @doc "Retires shortcut focus across exclusive cover without dropping the selected rail."
  @spec interrupt_focus(State.t()) :: State.t()
  def interrupt_focus(%State{extension_surfaces: %{sidebar_view: %{selected: nil}}} = state),
    do: state

  def interrupt_focus(%State{extension_surfaces: %{sidebar_view: view}} = state),
    do: State.install_sidebar_view(state, %{view | focus_lineage: make_ref()})

  defp install_selection(state, %{}, %{}, id) do
    state
    |> NativeFocus.select_legacy_rail(id)
    |> SidebarWorkflow.apply_selection(id)
    |> SessionsSidebarWorkflow.sidebar_focused(id)
  end

  defp install_selection(state, _requested, nil, <<_::binary>> = id)
       when id not in ["file_tree", "observatory", "sessions"],
       do: SidebarWorkflow.apply_selection(state, nil)

  defp install_selection(state, _requested, _selected, _id), do: state

  defp bind(
         %{
           offer: offer,
           offered: %{slot: %{key: key, revision: revision}, advice_slot: advice} = target
         },
         %{key: key, revision: revision} = slot,
         advice
       )
       when offer != nil,
       do: {offer, %{target | slot: slot, selected: elem(slot.value.selection, 0)}}

  defp bind(_prior, slot, advice) do
    offer = Publication.next_wire_id()
    {offer, Offers.bind(offer, slot, advice)}
  end

  @doc "Reads the fitted leading sidebar from Editor state without querying the registry."
  @spec left_entry(State.t()) :: Entry.t() | nil
  def left_entry(%State{extension_surfaces: %{sidebar_view: %{left_fitted?: false}}}), do: nil

  def left_entry(%State{extension_surfaces: %{sidebar_view: view}} = state),
    do: left_candidate(state, edge(state, :left).entry, view.left_selected)

  @spec left_candidate(State.t(), Entry.t() | nil, String.t() | nil) :: Entry.t() | nil
  defp left_candidate(state, candidate, selected) do
    builtins = BuiltinSurfaces.all(state)
    active_id = SidebarWorkflow.active_id(state)
    focus = Enum.find(builtins, &(&1.id == active_id and &1.visible? and &1.focused?))

    retained =
      case candidate do
        %Entry{id: ^selected, visible?: true} -> candidate
        _other -> Enum.find(builtins, &(&1.id == selected and &1.visible?))
      end

    cond do
      focus != nil -> focus
      match?(%Entry{focused?: true}, candidate) -> candidate
      retained != nil -> retained
      true -> Enum.reduce(builtins, candidate, &prefer_active_sidebar/2)
    end
  end

  @spec prefer_active_sidebar(Entry.t() | nil, Entry.t() | nil) :: Entry.t() | nil
  defp prefer_active_sidebar(%Entry{visible?: true} = entry, nil), do: entry

  defp prefer_active_sidebar(%Entry{visible?: true} = entry, active) do
    if {not entry.focused?, entry.priority, entry.id} <
         {not active.focused?, active.priority, active.id},
       do: entry,
       else: active
  end

  defp prefer_active_sidebar(_hidden, active), do: active

  @spec frame(State.t()) :: {Entry.t() | nil, Offers.target() | nil}
  def frame(state) do
    {left, binding} = project(state, left_entry(state), edge(state, :left))
    right = edge(state, :right)
    {left, Offers.pair(binding, right.offered)}
  end

  @spec right_frame(State.t()) :: Entry.t() | nil
  def right_frame(state) do
    right = edge(state, :right)
    {entry, _} = project(state, right.entry, right)
    entry
  end

  defp project(state, %Entry{} = entry, %{offer: offer} = view) when offer != nil do
    focused =
      NativeFocus.rail_focused?(state.extension_surfaces.native_focus, offer, entry.focused?)

    {%{
       entry
       | offer: offer,
         focused?: focused and MingaEditor.FocusOwner.exclusive_modal(state) == :none
     }, view.offered}
  end

  defp project(_state, entry, _view), do: {entry, nil}
end
