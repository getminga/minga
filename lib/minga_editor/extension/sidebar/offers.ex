defmodule MingaEditor.Extension.Sidebar.Offers do
  @moduledoc "Authorizes native sidebar actions against the contribution acknowledged as displayed."

  alias Minga.Extension.{Publication, PublicationValidation}
  alias Minga.RenderModel.UI.StructuredList
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Extension.Sidebar.{Dispatch, Entry, View}
  alias MingaEditor.State

  @typep control :: StructuredList.Control.t()
  @type target :: %{
          offer: pos_integer(),
          slot: Publication.slot(),
          rows: tuple(),
          selected: non_neg_integer(),
          controls: %{String.t() => control() | nil}
        }
  @type wire_action ::
          {:simple, pos_integer(), String.t(), non_neg_integer()}
          | {:payload, pos_integer(), String.t(), non_neg_integer(), non_neg_integer(),
             String.t()}

  @doc "Builds action lookup once per displayed action incarnation."
  @spec bind(pos_integer(), Publication.slot()) :: target()
  def bind(offer, slot) do
    snapshot = slot.value.snapshot

    identities = Enum.frequencies_by(snapshot.rows, &Map.get(&1, :id))

    rows =
      snapshot.rows
      |> Enum.map(fn row ->
        id = Map.get(row, :id)
        ambiguous? = id != nil and Map.fetch!(identities, id) > 1

        actions =
          if Map.get(row, :section_header?, false) or ambiguous?, do: %{}, else: row_actions(row)

        {id, actions}
      end)
      |> List.to_tuple()

    controls = controls(snapshot.controls)

    controls =
      case controls do
        %{"set_query" => %{kind: :filter} = query} ->
          Enum.reduce(~w(finish_filter select_next select_prev clear_filter), controls, fn id,
                                                                                           acc ->
            Map.put_new(acc, id, query)
          end)

        _other ->
          controls
      end

    {selected, _active} = slot.value.selection

    %{
      offer: offer,
      slot: slot,
      rows: rows,
      selected: selected,
      controls: Map.put(controls, "close", nil)
    }
  end

  @spec row_actions(map()) :: %{String.t() => control() | nil}
  defp row_actions(row) do
    row
    |> Map.get(:actions, [])
    |> controls()
    |> Map.put_new("visit", nil)
    |> Map.put_new("act_menu", nil)
  end

  @spec controls([control()]) :: %{String.t() => control()}
  defp controls(controls) do
    Enum.reduce(controls, %{}, fn control, by_id ->
      Map.update(by_id, control.action_id, control, fn _duplicate ->
        %{control | flags: Bitwise.bor(control.flags, StructuredList.control_disabled())}
      end)
    end)
  end

  @doc "Checks that native input names a currently admitted control in the acknowledged frame."
  @spec offered?(State.t(), wire_action()) :: boolean()
  def offered?(state, event), do: match?({:ok, _, _, _}, resolve(state, event))

  @doc "Dispatches an admitted native action using only the acknowledged row mapping."
  @spec dispatch(State.t(), wire_action()) :: State.t()
  def dispatch(state, event) do
    case resolve(state, event) do
      {:ok, target, action, context} ->
        id = target.slot.value.id
        slot = Sidebar.slot_for(Sidebar.table_for(state), target.slot.value)
        context = Map.put(context, :sidebar_id, id)

        Dispatch.run(state, slot, action, context, fn editor ->
          case resolve(editor, event) do
            {:ok, exact, "close", context} ->
              close(editor, exact, context)

            {:ok, exact, ^action, context} ->
              editor |> Sidebar.pointer_focus(id) |> invoke(exact.slot, action, context)

            _stale ->
              editor
          end
        end)

      :error ->
        state
    end
  end

  @spec resolve(State.t(), wire_action()) :: {:ok, target(), String.t(), map()} | :error
  defp resolve(%State{extension_surfaces: surfaces}, event) do
    with {offer, action, row, wire} <- input(event),
         true <- action != "",
         %{offer: ^offer, slot: slot} = target <- surfaces.displayed_sidebar_offer,
         %{offer: ^offer} <- surfaces.sidebar_view,
         true <- surfaces.panel_publication == slot.origin.host,
         true <- Publication.current?(slot.origin.host, slot.key, slot.revision),
         {:ok, control, item_id} <- control(target, action, row),
         true <- enabled?(control),
         {:ok, context} <- wire_context(wire, action, control, row),
         true <- action == "close" or slot.value.action_handler != nil do
      context = Map.merge(context, %{row_id: row, offer: offer, origin: :surface})
      context = if item_id, do: Map.put(context, :item_id, item_id), else: context
      context = if control, do: Map.put(context, :control_value, control.value), else: context
      {:ok, target, action, context}
    else
      _unoffered -> :error
    end
  end

  @spec input(wire_action()) :: {pos_integer(), String.t(), non_neg_integer(), term()}
  defp input({:simple, offer, action, row}), do: {offer, action, row, :simple}

  defp input({:payload, offer, action, row, aux, payload}),
    do: {offer, action, row, {:payload, aux, payload}}

  @spec control(target(), String.t(), non_neg_integer()) ::
          {:ok, control() | nil, String.t() | nil} | :error
  defp control(%{controls: controls}, action, 0) do
    case Map.fetch(controls, action) do
      {:ok, control} -> {:ok, control, nil}
      :error -> :error
    end
  end

  defp control(%{rows: rows, controls: controls, selected: selected}, action, row)
       when row > 0 and row <= tuple_size(rows) do
    {item_id, actions} = elem(rows, row - 1)

    case Map.fetch(actions, action) do
      {:ok, control} ->
        {:ok, control, item_id}

      :error
      when action == "open_split_menu" and row == selected and is_map_key(actions, "visit") ->
        case Map.fetch(controls, action) do
          {:ok, %{kind: :footer} = control} -> {:ok, control, item_id}
          _unoffered -> :error
        end

      :error ->
        :error
    end
  end

  defp control(_target, _action, _row), do: :error

  @spec enabled?(control() | nil) :: boolean()
  defp enabled?(nil), do: true
  defp enabled?(control), do: Bitwise.band(control.flags, StructuredList.control_disabled()) == 0

  @spec wire_context(term(), String.t(), control() | nil, non_neg_integer()) ::
          {:ok, map()} | :error
  defp wire_context({:payload, 0, payload}, "set_query", %{kind: :filter}, 0) do
    if PublicationValidation.text?(payload),
      do: {:ok, %{payload: payload, aux_id: 0}},
      else: :error
  end

  defp wire_context(:simple, "set_query", %{kind: :filter}, _row), do: :error
  defp wire_context(:simple, _action, _control, _row), do: {:ok, %{}}
  defp wire_context(_wire, _action, _control, _row), do: :error

  @doc "Closes the Editor-selected replacement through its usual action advice."
  @spec close_active(State.t(), String.t()) :: State.t()
  def close_active(%State{extension_surfaces: %{sidebar_view: %{offered: target}}} = state, id) do
    case target do
      %{slot: %{value: %{id: ^id}}} ->
        slot = Sidebar.slot_for(Sidebar.table_for(state), target.slot.value)
        context = %{sidebar_id: id, row_id: 0}
        Dispatch.run(state, slot, "close", context, &close(&1, target, context))

      _unavailable ->
        state
    end
  end

  @spec close(State.t(), target(), map()) :: State.t()
  defp close(state, %{slot: slot}, context) do
    case Publication.close_sidebar(
           slot.origin,
           {slot.key, slot.revision},
           &Entry.set_visible(&1, false)
         ) do
      {:ok, %{value: %{notify_on_close?: true}} = hidden} ->
        state |> View.capture() |> invoke(hidden, "close", context)

      {:ok, _hidden} ->
        View.capture(state)

      {:error, _stale} ->
        state
    end
  end

  @spec invoke(State.t(), Publication.slot(), String.t(), map()) :: State.t()
  defp invoke(state, slot, action, context) do
    case Sidebar.invoke_bound(slot, state, action, context) do
      {:ok, changed} -> View.capture(changed)
      _unhandled -> state
    end
  end
end
