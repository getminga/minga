defmodule MingaEditor.Extension.Sidebar.View do
  @moduledoc "Pins the Editor’s left rail selection and the extension snapshot prepared for display."

  alias Minga.Extension.Publication
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Extension.Sidebar.{Entry, Offers}
  alias MingaEditor.Shell.Traditional.{SessionsSidebarWorkflow, SidebarWorkflow}
  alias MingaEditor.State

  defstruct [:head, :selected, :selection_marker, :slot, :entry, :offer, :offered]

  @type t :: %__MODULE__{
          head: Publication.sidebar_head() | nil,
          selected: Publication.key() | nil,
          selection_marker: {reference(), boolean()} | nil,
          slot: Publication.slot() | nil,
          entry: Entry.t() | nil,
          offer: pos_integer() | nil,
          offered: Offers.extension_target() | nil
        }

  @doc "Applies newly published focus requests and captures a single immutable sidebar view."
  @spec capture(State.t()) :: State.t()
  def capture(%State{extension_surfaces: %{sidebar_view: prior}} = state) do
    with {:ok, host} <- Publication.host(Sidebar.table_for(state)) do
      capture_host(state, prior, host, Publication.sidebar_head(host))
    else
      {:error, _unavailable} -> state
    end
  end

  @spec capture_host(State.t(), t(), Publication.t(), Publication.sidebar_head() | nil) ::
          State.t()
  defp capture_host(state, %{head: nil}, _host, {_version, nil, nil}), do: state

  defp capture_host(state, prior, host, {_version, request, fallback} = head) do
    active_id = SidebarWorkflow.active_id(state)
    new_request? = prior.head == nil or elem(prior.head, 1) != request
    requested = if new_request?, do: Sidebar.requested_slot(host, request)
    id = if requested, do: elem(requested.key, 3), else: active_id

    selected =
      cond do
        requested ->
          requested

        id in [nil, "file_tree", "observatory", "sessions"] ->
          nil

        head == prior.head and prior.selected != nil and elem(prior.selected, 3) == id ->
          prior.slot

        true ->
          Publication.sidebar(host, id)
      end

    selected =
      if new_request? and request != nil and is_nil(requested),
        do: nil,
        else: admit_selection(selected, prior, id, new_request? and requested != nil)

    slot =
      cond do
        selected ->
          selected

        fallback == nil ->
          nil

        head == prior.head and prior.slot != nil and elem(prior.slot.key, 3) == fallback ->
          prior.slot

        true ->
          Publication.sidebar(host, fallback)
      end

    advice_slot =
      if slot do
        local_id = elem(slot.key, 3)
        Publication.sidebar_replacement(host, :provider, local_id) || local_id
      end

    if Publication.sidebar_head(host) == head do
      install(state, prior, head, requested, id, selected, slot, advice_slot)
    else
      # This owner publishes before its wakeup. Leave the entire prior view
      # intact until the pending message gives us a fresh capture.
      state
    end
  end

  defp capture_host(state, _prior, _host, nil), do: state

  @spec admit_selection(Publication.slot() | nil, t(), String.t() | nil, boolean()) ::
          Publication.slot() | nil
  defp admit_selection(
         %{card_id: card_id, value: %{visible?: true}} = slot,
         prior,
         id,
         new_request?
       ) do
    prior_key = prior.selected

    cond do
      new_request? ->
        slot

      prior_key == nil or elem(prior_key, 3) != id ->
        slot

      prior_key != slot.key or not match?(%{card_id: ^card_id}, prior.slot) ->
        nil

      match?({_, false}, slot.value.focus_request) and
          slot.value.focus_request != prior.selection_marker ->
        nil

      true ->
        slot
    end
  end

  defp admit_selection(_hidden, _prior, _id, _new_request?), do: nil

  @spec install(
          State.t(),
          t(),
          Publication.sidebar_head(),
          Publication.slot() | nil,
          String.t() | nil,
          Publication.slot() | nil,
          Publication.slot() | nil,
          String.t() | nil
        ) :: State.t()
  defp install(state, prior, head, requested, id, selected, slot, advice_slot) do
    state =
      cond do
        requested && selected ->
          state
          |> SidebarWorkflow.apply_selection(id)
          |> SessionsSidebarWorkflow.sidebar_focused(id)

        id not in [nil, "file_tree", "observatory", "sessions"] and selected == nil ->
          SidebarWorkflow.apply_selection(state, nil)

        true ->
          state
      end

    entry = if slot, do: Entry.set_focused(slot.value, selected != nil)

    view = %__MODULE__{
      head: head,
      selected: if(selected, do: selected.key),
      selection_marker: if(selected, do: selected.value.focus_request),
      slot: slot,
      entry: entry
    }

    state = State.install_sidebar_view(state, view)

    if slot &&
         match?(
           %Entry{id: id, source: source}
           when id not in ["git_status", "file_tree", "sessions", "observatory"] and
                  source != :builtin,
           Sidebar.active_in_editor(state)
         ) do
      {offer, offered} = bind(prior, slot, advice_slot)

      state =
        if prior.offer == nil, do: SessionsSidebarWorkflow.withdraw_offer(state), else: state

      State.install_sidebar_view(state, %{view | offer: offer, offered: offered})
    else
      state
    end
  end

  @spec bind(t(), Publication.slot(), String.t()) :: {pos_integer(), Offers.extension_target()}
  defp bind(
         %{
           offer: offer,
           offered: %{slot: %{key: key, revision: revision}, advice_slot: advice_slot} = target
         },
         %{key: key, revision: revision} = slot,
         advice_slot
       )
       when offer != nil,
       do: {offer, %{target | slot: slot, selected: elem(slot.value.selection, 0)}}

  defp bind(_prior, slot, advice_slot) do
    offer = Publication.next_wire_id()
    {offer, Offers.bind(offer, slot, advice_slot)}
  end

  @doc "Returns the active sidebar and its exact native controls from the same pinned view."
  @spec frame(State.t()) :: {Entry.t() | nil, Offers.extension_target() | nil}
  def frame(%State{extension_surfaces: %{sidebar_view: view}} = state) do
    case Sidebar.active_in_editor(state) do
      %Entry{source: source} = entry when source != :builtin and view.offer != nil ->
        {%{entry | offer: view.offer}, view.offered}

      other ->
        {other, nil}
    end
  end
end
