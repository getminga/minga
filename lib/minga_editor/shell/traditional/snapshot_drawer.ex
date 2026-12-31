defmodule MingaEditor.Shell.Traditional.SnapshotDrawer do
  @moduledoc "Editor-owned descriptor and interaction dispatch for the singleton snapshot list slot."

  alias Minga.RenderModel.UI.{EmptyList, StructuredList}
  alias MingaEditor.FocusOwner
  alias MingaEditor.Input.SnapshotDrawer.KeyBinding
  alias MingaEditor.Shell.Traditional.GroupedDrawer
  alias MingaEditor.Shell.Traditional.State, as: Shell
  alias MingaEditor.State

  @type data :: %{required(:offer) => pos_integer(), optional(atom()) => term()}
  @enforce_keys [:descriptor, :data, :model]
  defstruct [:descriptor, :data, :model, :filter_offer]

  @type t :: %__MODULE__{
          descriptor: module(),
          data: data(),
          model: StructuredList.t(),
          filter_offer: pos_integer() | nil
        }

  @callback project(data(), boolean()) :: StructuredList.t()
  @callback input_handler() :: module()
  @callback native_key_policy() :: KeyBinding.policy()
  @callback same_row_targets?(data(), data()) :: boolean()
  @callback retire_presentation(data()) :: data()
  @callback click(State.t(), String.t(), non_neg_integer()) :: State.t()
  @callback click_held_row(State.t(), pos_integer(), String.t(), pos_integer()) ::
              {:handled, State.t()} | :unhandled
  @callback set_query(State.t(), String.t(), :native | :keyboard) :: State.t()
  @callback payload(
              State.t(),
              pos_integer(),
              String.t(),
              non_neg_integer(),
              non_neg_integer(),
              String.t()
            ) :: State.t()
  @optional_callbacks native_key_policy: 0,
                      same_row_targets?: 2,
                      retire_presentation: 1,
                      click_held_row: 4,
                      set_query: 3,
                      payload: 6

  @doc "Captures the registered keyboard policy beside the drawer projection."
  @spec key_policy(State.t()) :: KeyBinding.policy()
  def key_policy(state) do
    case shown(state) do
      %__MODULE__{descriptor: descriptor} ->
        if function_exported?(descriptor, :native_key_policy, 0),
          do: descriptor.native_key_policy(),
          else: {:visit, %{}}

      nil ->
        {:visit, %{}}
    end
  end

  @doc "Creates the single bound projection used both to render and to authorize intents."
  @spec bind(module(), data()) :: t()
  def bind(descriptor, data) do
    model = %{
      descriptor.project(data, true)
      | surface_id: :snapshot_drawer,
        placement: :drawer,
        instance_id: 0,
        offer: data.offer,
        focused?: false,
        dep_key: make_ref()
    }

    %__MODULE__{descriptor: descriptor, data: data, model: model}
  end

  @doc "Updates content without allowing an existing offer to change its action or row bindings."
  @spec update(t(), data()) :: t()
  def update(%__MODULE__{descriptor: descriptor, data: old} = binding, data) do
    next = bind(descriptor, data)
    next = %{next | filter_offer: retained_filter_offer(binding, next)}

    next =
      if next.model.rows === binding.model.rows do
        %{next | model: %{next.model | rows: binding.model.rows, dep_key: binding.model.dep_key}}
      else
        next
      end

    cond do
      data.offer > old.offer ->
        next

      data.offer < old.offer ->
        reoffer(next)

      same_actions?(binding.model, next.model) and same_row_targets?(descriptor, old, data) ->
        next

      true ->
        reoffer(next)
    end
  end

  @spec same_row_targets?(module(), data(), data()) :: boolean()
  defp same_row_targets?(descriptor, old, next) do
    if function_exported?(descriptor, :same_row_targets?, 2),
      do: descriptor.same_row_targets?(old, next),
      else: GroupedDrawer.same_row_targets?(old, next)
  end

  @spec same_actions?(StructuredList.t(), StructuredList.t()) :: boolean()
  defp same_actions?(old, next) do
    same_controls?(old.controls, next.controls) and
      banner_target(old.banner) == banner_target(next.banner) and
      same_hints?(old.hints, next.hints) and
      same_empty_action_ids?(empty_actions(old.empty), empty_actions(next.empty)) and
      same_rows?(old.rows, next.rows)
  end

  @spec banner_target(StructuredList.Banner.t() | nil) :: {non_neg_integer(), String.t()} | nil
  defp banner_target(nil), do: nil
  defp banner_target(banner), do: {banner.id, banner.action_id}

  @spec empty_actions(EmptyList.t() | nil) :: [EmptyList.Action.t()]
  defp empty_actions(nil), do: []
  defp empty_actions(empty), do: empty.actions

  @spec same_empty_action_ids?([EmptyList.Action.t()], [EmptyList.Action.t()]) :: boolean()
  defp same_empty_action_ids?([%{id: id} | old], [%{id: id} | next]),
    do: same_empty_action_ids?(old, next)

  defp same_empty_action_ids?([], []), do: true
  defp same_empty_action_ids?(_old, _next), do: false

  @spec same_hints?([StructuredList.Hint.t()], [StructuredList.Hint.t()]) :: boolean()
  defp same_hints?([%{action_id: ""} | old], next), do: same_hints?(old, next)
  defp same_hints?(old, [%{action_id: ""} | next]), do: same_hints?(old, next)

  defp same_hints?([%{action_id: action} | old], [%{action_id: action} | next]),
    do: same_hints?(old, next)

  defp same_hints?([], []), do: true
  defp same_hints?(_old, _next), do: false

  @spec same_controls?([StructuredList.Control.t()], [StructuredList.Control.t()]) :: boolean()
  defp same_controls?([%{action_id: action, flags: old_flags} | old], [
         %{action_id: action, flags: flags} | next
       ]) do
    Bitwise.band(Bitwise.bxor(old_flags, flags), StructuredList.control_disabled()) == 0 and
      same_controls?(old, next)
  end

  defp same_controls?([], []), do: true
  defp same_controls?(_old, _next), do: false

  @spec same_rows?(StructuredList.rows_source(), StructuredList.rows_source()) :: boolean()
  defp same_rows?(rows, rows), do: true

  defp same_rows?([%{id: id, flags: old_flags, actions: old_actions} | old], [
         %{id: id, flags: flags, actions: actions} | next
       ]) do
    target_flags =
      Bitwise.bor(StructuredList.row_section_header(), StructuredList.row_actionable())

    Bitwise.band(Bitwise.bxor(old_flags, flags), target_flags) == 0 and
      same_controls?(old_actions, actions) and same_rows?(old, next)
  end

  defp same_rows?(_old, _next), do: false

  @doc "Binds a new presentation without inheriting authority from a previous one."
  @spec new_presentation(module(), data()) :: t()
  def new_presentation(descriptor, data) do
    data =
      if Map.get(data, :query_active?),
        do: GroupedDrawer.set_query_active(data, false),
        else: data

    data =
      if function_exported?(descriptor, :retire_presentation, 1),
        do: descriptor.retire_presentation(data),
        else: data

    bind(descriptor, %{data | offer: GroupedDrawer.next_offer()})
  end

  @spec reoffer(t()) :: t()
  defp reoffer(%__MODULE__{descriptor: descriptor, data: data, filter_offer: filter_offer}) do
    next = bind(descriptor, %{data | offer: GroupedDrawer.next_offer()})
    %{next | filter_offer: filter_offer}
  end

  @spec retained_filter_offer(t(), t()) :: pos_integer() | nil
  defp retained_filter_offer(old, next) do
    if query_enabled?(next.model) and
         not (Map.get(old.data, :query_active?, false) and
                not Map.get(next.data, :query_active?, false)),
       do: old.filter_offer
  end

  @spec query_enabled?(StructuredList.t()) :: boolean()
  defp query_enabled?(%StructuredList{controls: controls}),
    do: one_query_control?(controls, false)

  @spec one_query_control?([StructuredList.Control.t()], boolean()) :: boolean()
  defp one_query_control?([], found?), do: found?

  defp one_query_control?([%{kind: :filter, action_id: "set_query", flags: flags} | rest], found?) do
    cond do
      Bitwise.band(flags, StructuredList.control_disabled()) != 0 ->
        one_query_control?(rest, found?)

      found? ->
        false

      true ->
        one_query_control?(rest, true)
    end
  end

  defp one_query_control?([_other | rest], found?), do: one_query_control?(rest, found?)

  @doc "Issues one filter offer for an eligible field, independently of its rows."
  @spec offer_filter(t()) :: t()
  def offer_filter(%__MODULE__{filter_offer: nil, model: model} = binding) do
    if query_enabled?(model),
      do: %{binding | filter_offer: GroupedDrawer.next_offer()},
      else: binding
  end

  def offer_filter(%__MODULE__{} = binding), do: binding

  @doc "Ends an edit and withdraws its authority, retaining the query and selection."
  @spec end_edit(t()) :: t()
  def end_edit(%__MODULE__{data: %{query_active?: true} = data} = binding),
    do: update(%{binding | filter_offer: nil}, GroupedDrawer.set_query_active(data, false))

  def end_edit(%__MODULE__{} = binding), do: %{binding | filter_offer: nil}

  @doc "Projects the inert filter offer only for the focused occupant."
  @spec present(t(), boolean()) :: StructuredList.t()
  def present(%__MODULE__{model: model, filter_offer: offer}, true) when is_integer(offer) do
    metadata = %StructuredList.Control{
      kind: :filter,
      action_id: "filter_offer",
      label: "",
      value: Integer.to_string(offer),
      flags: StructuredList.control_disabled()
    }

    %{model | focused?: true, controls: [metadata | model.controls]}
  end

  def present(%__MODULE__{model: model}, true), do: %{model | focused?: true}

  def present(%__MODULE__{model: model}, false) do
    %{
      model
      | controls: without_keys(model.controls),
        hints: Enum.reject(model.hints, &(&1.action_id == "")),
        empty: without_empty_keys(model.empty)
    }
  end

  @spec without_keys([map()]) :: [map()]
  defp without_keys(controls), do: Enum.map(controls, &%{&1 | key: ""})

  @spec without_empty_keys(Minga.RenderModel.UI.EmptyList.t() | nil) ::
          Minga.RenderModel.UI.EmptyList.t() | nil
  defp without_empty_keys(nil), do: nil
  defp without_empty_keys(empty), do: %{empty | actions: without_keys(empty.actions)}

  @doc "Synchronizes the top binding with the actual input owner before publishing a frame."
  @spec synchronize_filter(State.t()) :: State.t()
  def synchronize_filter(state) do
    case shown(state) do
      %__MODULE__{} ->
        if FocusOwner.derive(state).surface == :snapshot_drawer do
          GroupedDrawer.update_traditional_state(state, &Shell.offer_snapshot_filter/1)
        else
          retire_filter(state)
        end

      nil ->
        state
    end
  end

  @doc "Withdraws the filter while the visible drawer loses its keyboard owner."
  @spec retire_filter(State.t()) :: State.t()
  def retire_filter(state),
    do: GroupedDrawer.update_traditional_state(state, &Shell.retire_snapshot_filter/1)

  @doc "Withdraws the visible drawer's row and filter authority from the previous connection."
  @spec retire_connection(State.t()) :: State.t()
  def retire_connection(state),
    do: GroupedDrawer.update_traditional_state(state, &Shell.expire_snapshot_connection/1)

  @doc "The visible descriptor, also the sole owner of the wire slot's live offer."
  @spec shown(State.t()) :: t() | nil
  def shown(%State{shell_runtime: %{state: %Shell{} = shell}}), do: Shell.snapshot_drawer(shell)
  def shown(%State{}), do: nil

  @doc "Returns the displayed data for this descriptor, not a drawer covered by another."
  @spec shown(State.t(), module()) :: data() | nil
  def shown(state, descriptor) do
    case shown(state) do
      %__MODULE__{descriptor: ^descriptor, data: data} -> data
      _other -> nil
    end
  end

  @doc "Closes the drawer and restores the preceding occupant."
  @spec close(State.t(), module()) :: State.t()
  def close(%State{shell_runtime: %{state: %Shell{} = shell}} = state, descriptor) do
    offer =
      MingaEditor.Shell.Traditional.OutputDrawerWorkflow.offer_on_uncover(
        shell,
        {:snapshot, descriptor}
      )

    GroupedDrawer.update_traditional_state(
      state,
      &Shell.close_snapshot_drawer(&1, descriptor, offer)
    )
  end

  def close(%State{} = state, _descriptor), do: state

  @doc "Dispatches a simple intent only to the visible drawer at its current offer."
  @spec click(State.t(), pos_integer(), String.t(), non_neg_integer()) :: State.t()
  def click(state, offer, action, 0) when action in ["finish_filter", "clear_filter"] do
    case shown(state) do
      %__MODULE__{descriptor: drawer} = binding ->
        if admits_filter?(state, binding, offer),
          do: state |> retire_filter() |> drawer.click(action, 0) |> synchronize_filter(),
          else: state

      nil ->
        state
    end
  end

  def click(state, _offer, action, _row)
      when action in ["filter_offer", "set_query", "finish_filter", "clear_filter"],
      do: state

  def click(state, offer, action, row) do
    case shown(state) do
      %__MODULE__{} = binding -> click_target(state, binding, offer, action, row)
      nil -> state
    end
  end

  @spec click_target(State.t(), t(), pos_integer(), String.t(), non_neg_integer()) :: State.t()
  defp click_target(state, %__MODULE__{descriptor: drawer, model: model}, offer, action, row) do
    case click_held_row(state, drawer, offer, action, row) do
      {:handled, updated} ->
        updated

      :unhandled ->
        if model.offer == offer and allowed?(model, action, row),
          do: drawer.click(state, action, row),
          else: state
    end
  end

  @spec click_held_row(State.t(), module(), pos_integer(), String.t(), non_neg_integer()) ::
          {:handled, State.t()} | :unhandled
  defp click_held_row(state, drawer, offer, action, row) when offer > 0 and row > 0 do
    if function_exported?(drawer, :click_held_row, 4),
      do: drawer.click_held_row(state, offer, action, row),
      else: :unhandled
  end

  defp click_held_row(_state, _drawer, _offer, _action, _row), do: :unhandled

  @doc "Dispatches payload intents to the current filter or row authority."
  @spec payload(
          State.t(),
          pos_integer(),
          String.t(),
          non_neg_integer(),
          non_neg_integer(),
          String.t()
        ) :: State.t()
  def payload(state, offer, "set_query", 0, 0, text) do
    case shown(state) do
      %__MODULE__{descriptor: drawer} = binding ->
        if String.valid?(text) and admits_filter?(state, binding, offer) and
             function_exported?(drawer, :set_query, 3),
           do: drawer.set_query(state, text, :native),
           else: state

      nil ->
        state
    end
  end

  def payload(state, _offer, action, _row, _aux, _text)
      when action in ["set_query", "filter_offer", "finish_filter", "clear_filter"],
      do: state

  def payload(state, offer, action, row, aux, text) do
    case shown(state) do
      %__MODULE__{descriptor: drawer, model: %{offer: ^offer} = model} ->
        if allowed?(model, action, row) and function_exported?(drawer, :payload, 6),
          do: drawer.payload(state, offer, action, row, aux, text),
          else: state

      _absent_or_stale ->
        state
    end
  end

  @spec admits_filter?(State.t(), t(), pos_integer()) :: boolean()
  defp admits_filter?(state, binding, offer),
    do: binding.filter_offer == offer and FocusOwner.derive(state).surface == :snapshot_drawer

  @spec allowed?(StructuredList.t(), String.t(), non_neg_integer()) :: boolean()
  defp allowed?(list, action, 0) do
    control?(list.controls, action) or
      Enum.any?(list.hints, &(&1.action_id == action)) or
      (list.empty != nil and Enum.any?(list.empty.actions, &(&1.id == action))) or
      (list.banner != nil and list.banner.action_id == action) or
      (action in ["select_next", "select_prev"] and
         control?(list.controls, "set_query"))
  end

  defp allowed?(list, action, row_id) do
    case Enum.find(StructuredList.rows(list), &(&1.id == row_id)) do
      nil ->
        false

      row ->
        Bitwise.band(row.flags, StructuredList.row_section_header()) == 0 and
          ((action in ["visit", "act_menu"] and
              Bitwise.band(row.flags, StructuredList.row_actionable()) != 0) or
             control?(row.actions, action))
    end
  end

  @spec control?([StructuredList.Control.t()], String.t()) :: boolean()
  defp control?(controls, action) do
    Enum.any?(controls, fn control ->
      control.action_id == action and
        Bitwise.band(control.flags, StructuredList.control_disabled()) == 0
    end)
  end
end
