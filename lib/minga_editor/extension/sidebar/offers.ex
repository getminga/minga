defmodule MingaEditor.Extension.Sidebar.Offers do
  @moduledoc "Authorizes native sidebar actions against the contribution acknowledged as displayed."

  alias Minga.Extension.{Publication, PublicationValidation}
  alias Minga.RenderModel.UI.StructuredList
  alias MingaEditor.Extension.NativeFocus
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Extension.Sidebar.{Dispatch, Entry, View}
  alias MingaEditor.FocusOwner
  alias MingaEditor.Shell.Traditional.SessionsSidebarWorkflow
  alias MingaEditor.State

  @typep control :: StructuredList.Control.t()

  @type extension_target :: %{
          provider: :extension,
          advice_slot: String.t(),
          offer: pos_integer(),
          slot: Publication.slot(),
          rows: tuple(),
          selected: non_neg_integer(),
          controls: %{String.t() => control() | nil}
        }
  @type stock_choice :: %{
          item_id: String.t(),
          actions: %{String.t() => control() | nil},
          approval: {pid(), MingaAgent.ToolApproval.Target.t(), pos_integer()} | nil
        }
  @type stock_target :: %{
          provider: :sessions,
          offer: pos_integer(),
          revision: reference(),
          controls: %{String.t() => control() | nil},
          rows: %{pos_integer() => stock_choice()},
          selected: non_neg_integer(),
          banner: {String.t(), String.t()} | nil,
          filter_alias: {pos_integer(), %{String.t() => control() | nil}} | nil
        }
  @type target ::
          extension_target()
          | stock_target()
          | {:pair, extension_target() | stock_target(), extension_target()}

  @spec pair(target() | nil, extension_target() | nil) :: target() | nil
  def pair(nil, right), do: right
  def pair(left, nil), do: left
  def pair(left, right), do: {:pair, left, right}

  @spec lookup(target() | nil, pos_integer()) :: extension_target() | stock_target() | nil
  def lookup({:pair, _, %{offer: offer} = right}, offer), do: right
  def lookup({:pair, left, _}, offer), do: lookup(left, offer)
  def lookup(%{offer: offer} = target, offer), do: target
  def lookup(%{provider: :sessions, filter_alias: {offer, _}} = target, offer), do: target
  def lookup(_, _), do: nil
  @type stock_action :: %{item_id: String.t() | nil, row_id: non_neg_integer(), approval: term()}
  @type wire_action ::
          {:simple, pos_integer(), String.t(), non_neg_integer()}
          | {:payload, pos_integer(), String.t(), non_neg_integer(), non_neg_integer(),
             String.t()}

  @doc "Builds action lookup once per displayed action incarnation."
  @spec bind(pos_integer(), Publication.slot(), String.t()) :: extension_target()
  def bind(offer, slot, advice_slot) do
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

    {selected, _active} = slot.value.selection

    %{
      provider: :extension,
      advice_slot: advice_slot,
      offer: offer,
      slot: slot,
      rows: rows,
      selected: selected,
      controls: snapshot.controls |> surface_controls() |> Map.put("close", nil)
    }
  end

  @doc "Pins the exact stock actions and logical row keys emitted by this list."
  @spec bind_sessions(StructuredList.t(), %{pos_integer() => map()}) :: stock_target()
  def bind_sessions(%StructuredList{} = model, entries) do
    rows =
      Map.new(model.rows, fn row ->
        entry = Map.fetch!(entries, row.id)

        actions =
          row.actions
          |> controls([:toolbar, :row_action])
          |> add_row_action(row.flags, StructuredList.row_actionable(), "visit")
          |> add_row_action(row.flags, StructuredList.row_actionable(), "act_menu")
          |> add_row_action(row.flags, StructuredList.row_expandable(), "toggle")

        {row.id, %{item_id: entry.key, actions: actions, approval: approval(entry)}}
      end)

    controls =
      model.controls
      |> surface_controls()
      |> add_empty_actions(model.empty)

    %{
      provider: :sessions,
      offer: model.offer,
      revision: make_ref(),
      controls: controls,
      rows: rows,
      selected: model.selected_id,
      banner: banner_action(model.banner, rows),
      filter_alias: nil
    }
  end

  @spec add_row_action(map(), byte(), byte(), String.t()) :: map()
  defp add_row_action(actions, flags, bit, name) do
    if Bitwise.band(flags, bit) != 0, do: Map.put_new(actions, name, nil), else: actions
  end

  @spec add_empty_actions(map(), Minga.RenderModel.UI.EmptyList.t() | nil) :: map()
  defp add_empty_actions(controls, nil), do: controls

  defp add_empty_actions(controls, empty) do
    Enum.reduce(empty.actions, controls, &Map.put_new(&2, &1.id, nil))
  end

  @spec banner_action(StructuredList.Banner.t() | nil, map()) :: {String.t(), String.t()} | nil
  defp banner_action(%{action_id: action, id: row}, rows) when action != "" do
    case Map.get(rows, row) do
      %{item_id: key} -> {action, key}
      nil -> nil
    end
  end

  defp banner_action(_banner, _rows), do: nil

  @spec approval(map()) :: {pid(), MingaAgent.ToolApproval.Target.t(), pos_integer()} | nil
  defp approval(%{pid: pid, approval: %{approval: %{target: target}}, approval_offer: offer})
       when is_pid(pid) and offer > 0, do: {pid, target, offer}

  defp approval(_entry), do: nil

  @filter_actions ~w(set_query finish_filter clear_filter select_next select_prev)

  @spec surface_controls([control()]) :: %{String.t() => control() | nil}
  defp surface_controls(controls) do
    actions = controls(controls, [:toolbar, :filter, :footer])

    case actions do
      %{"set_query" => %{kind: :filter} = query} ->
        if enabled?(query) and query_visible?(query) do
          Enum.reduce(@filter_actions -- ["set_query"], actions, &Map.put_new(&2, &1, query))
        else
          Map.delete(actions, "set_query")
        end

      _other ->
        actions
    end
  end

  @spec query_visible?(control()) :: boolean()
  defp query_visible?(query) do
    Bitwise.band(query.flags, StructuredList.control_active()) != 0 or query.value != ""
  end

  @spec row_actions(map()) :: %{String.t() => control() | nil}
  defp row_actions(row) do
    row
    |> Map.get(:actions, [])
    |> controls([:toolbar, :row_action])
    |> Map.put_new("visit", nil)
    |> Map.put_new("act_menu", nil)
  end

  @spec controls([control()], [StructuredList.control_kind()]) :: %{String.t() => control()}
  defp controls(controls, placements) do
    controls
    |> Stream.filter(&(&1.kind in placements and &1.action_id != ""))
    |> Enum.reduce(%{}, fn control, by_id ->
      Map.update(by_id, control.action_id, control, fn _duplicate ->
        %{control | flags: Bitwise.bor(control.flags, StructuredList.control_disabled())}
      end)
    end)
  end

  @doc "Retains only a filter declaration from an earlier acknowledged stock frame."
  @spec retain_filter_alias(State.t(), stock_target()) :: stock_target()
  def retain_filter_alias(state, target) do
    case SessionsSidebarWorkflow.state(state) do
      %{filter_open?: true, filter_offer: offer}
      when is_integer(offer) and offer != target.offer ->
        previous = state.extension_surfaces.displayed_sidebar_offer
        %{target | filter_alias: retained_filter(previous, offer)}

      _other ->
        target
    end
  end

  @spec retained_filter(target() | nil, pos_integer()) ::
          {pos_integer(), %{String.t() => control() | nil}} | nil
  defp retained_filter({:pair, left, _}, offer), do: retained_filter(left, offer)

  defp retained_filter(%{provider: :sessions, offer: offer, controls: controls}, offer),
    do: {offer, Map.take(controls, @filter_actions)}

  defp retained_filter(%{provider: :sessions, filter_alias: {offer, _} = alias_binding}, offer),
    do: alias_binding

  defp retained_filter(_unavailable, _offer), do: nil

  @doc "Checks that native input names a currently admitted control in the acknowledged frame."
  @spec offered?(State.t(), wire_action()) :: boolean()
  def offered?(state, event) do
    case resolve(state, event) do
      :error -> false
      _admitted -> true
    end
  end

  @type keyboard_witness :: {Publication.key(), reference(), reference(), pos_integer()}

  @doc "Names the scope of an extension provider, independently of focus and ACK authority."
  @spec shortcut_scope(target() | nil) :: NativeFocus.scope() | nil
  def shortcut_scope(%{
        provider: :extension,
        slot: %{
          value: %{
            source: {:extension, _} = source,
            id: id,
            display_name: title,
            input_handler: handler
          }
        }
      })
      when handler in [nil, MingaEditor.Input.Sidebar],
      do: {source, {:sidebar, id}, title}

  def shortcut_scope(_other), do: nil

  @doc "Recognizes an acknowledged extension rail without trusting Sessions or an alias."
  @spec extension_offer?(State.t(), pos_integer()) :: boolean()
  def extension_offer?(%{extension_surfaces: %{displayed_sidebar_offer: target}}, offer),
    do: match?(%{provider: :extension, offer: ^offer}, lookup(target, offer))

  @doc "Binds a native focus lineage to a live, exact acknowledged extension rail."
  @spec native_keyboard_witness(State.t(), pos_integer(), reference()) :: keyboard_witness() | nil
  def native_keyboard_witness(%{extension_surfaces: surfaces} = state, offer, lineage) do
    with %{provider: :extension, offer: ^offer, slot: slot, advice_slot: advice_slot} <-
           lookup(surfaces.displayed_sidebar_offer, offer),
         %{offer: ^offer} <- View.by_offer(surfaces.sidebar_view, offer) do
      if current_extension_offer?(surfaces.panel_publication, slot, advice_slot) and
           FocusOwner.exclusive_modal(state) == :none,
         do: {slot.key, slot.revision, lineage, offer}
    else
      _unfocused -> nil
    end
  end

  @doc "Captures the currently acknowledged offer only when its exact rail owns keyboard focus."
  @spec keyboard_witness(State.t()) :: keyboard_witness() | nil
  def keyboard_witness(%State{} = state) do
    case NativeFocus.occurrence(state) do
      {:rail, offer, lineage} -> native_keyboard_witness(state, offer, lineage)
      _not_native_rail -> if NativeFocus.legacy_rail?(state), do: legacy_keyboard_witness(state)
    end
  end

  @spec legacy_keyboard_witness(State.t()) :: keyboard_witness() | nil
  defp legacy_keyboard_witness(%State{extension_surfaces: surfaces} = state) do
    with %{selected: key, slot: %{revision: revision}, offer: offer, focus_lineage: lineage}
         when is_integer(offer) and is_reference(lineage) <- surfaces.sidebar_view,
         %{provider: :extension, offer: ^offer, slot: %{key: ^key, revision: ^revision}} <-
           lookup(surfaces.displayed_sidebar_offer, offer),
         %{surface: :sessions_sidebar} <- FocusOwner.derive(state) do
      {key, revision, lineage, offer}
    else
      _unfocused -> nil
    end
  end

  @doc "Dispatches a plain focused action without acquiring or replacing keyboard focus."
  @spec dispatch_key(State.t(), keyboard_witness(), String.t()) :: State.t()
  def dispatch_key(state, {_key, _revision, _lineage, offer} = witness, action),
    do: dispatch(state, {:simple, offer, action, 0}, {:keyboard, witness})

  @typep origin :: :pointer | {:keyboard, keyboard_witness()}

  @doc "Dispatches an admitted native action using only the acknowledged row mapping."
  @spec dispatch(State.t(), wire_action()) :: State.t()
  def dispatch(state, event), do: dispatch(state, event, :pointer)

  @spec dispatch(State.t(), wire_action(), origin()) :: State.t()
  defp dispatch(state, event, origin) do
    case resolve_origin(state, event, origin) do
      {:extension, target, action, context} ->
        id = target.slot.value.id
        slot = target.advice_slot

        Dispatch.run(state, slot, action, context, fn editor ->
          dispatch_extension(editor, event, action, id, origin)
        end)

      {:sessions, _action, _target, _context} ->
        SessionsSidebarWorkflow.dispatch_acknowledged(state, event)

      :error ->
        state
    end
  end

  @spec dispatch_extension(State.t(), wire_action(), String.t(), String.t(), origin()) ::
          State.t()
  defp dispatch_extension(state, event, action, id, origin) do
    case resolve_origin(state, event, origin) do
      {:extension, exact, "close", %{row_id: 0} = context} ->
        close(state, exact, context)

      {:extension, exact, ^action, context} ->
        state = if origin == :pointer, do: Sidebar.pointer_focus(state, id), else: state
        invoke(state, exact.slot, action, context)

      _stale ->
        state
    end
  end

  @typep resolved ::
           {:extension, extension_target(), String.t(), map()}
           | {:sessions, String.t(), stock_action(), map()}
           | :error

  @spec resolve_origin(State.t(), wire_action(), origin()) :: resolved()
  defp resolve_origin(state, event, :pointer), do: resolve(state, event)

  defp resolve_origin(state, event, {:keyboard, witness}) do
    if keyboard_witness(state) == witness, do: resolve(state, event), else: :error
  end

  @spec resolve(State.t(), wire_action()) :: resolved()
  defp resolve(state, event) do
    if FocusOwner.exclusive_modal(state) == :none do
      case lookup(state.extension_surfaces.displayed_sidebar_offer, elem(event, 1)) do
        %{provider: :extension} = target -> resolve_extension(state, target, event)
        %{provider: :sessions} = target -> resolve_sessions(state, target, event)
        _unacknowledged -> :error
      end
    else
      :error
    end
  end

  @spec resolve_extension(State.t(), extension_target(), wire_action()) ::
          {:extension, extension_target(), String.t(), map()} | :error
  defp resolve_extension(%State{extension_surfaces: surfaces}, target, event) do
    with {offer, action, row, wire} <- input(event),
         %{offer: ^offer, slot: slot, advice_slot: advice_slot} <- target,
         %{offer: ^offer} <- View.by_offer(surfaces.sidebar_view, offer),
         :ok <- admit_extension(surfaces.panel_publication, slot, advice_slot, action, row),
         {:ok, control, item_id} <- control(target, action, row),
         {:ok, context} <- enabled_wire_context(wire, action, control, row) do
      context =
        Map.merge(context, %{
          row_id: row,
          offer: offer,
          origin: :surface,
          sidebar_id: slot.value.id
        })

      context = if item_id, do: Map.put(context, :item_id, item_id), else: context
      context = if control, do: Map.put(context, :control_value, control.value), else: context
      {:extension, target, action, context}
    else
      _unoffered -> :error
    end
  end

  @spec admit_extension(
          Publication.t() | nil,
          Publication.slot(),
          String.t(),
          String.t(),
          non_neg_integer()
        ) ::
          :ok | :error
  defp admit_extension(host, slot, advice_slot, action, row) do
    if current_extension_offer?(host, slot, advice_slot) and
         ((action == "close" and row == 0) or slot.value.action_handler != nil),
       do: :ok,
       else: :error
  end

  @spec current_extension_offer?(Publication.t() | nil, Publication.slot(), String.t()) ::
          boolean()
  defp current_extension_offer?(host, slot, advice_slot) do
    host == slot.origin.host and
      Publication.sidebar_action_current?(host, slot.key, slot.revision, advice_slot)
  end

  @doc "Resolves an acknowledged stock action again immediately before a Sessions advice continuation."
  @spec sessions_action(State.t(), wire_action()) ::
          {:ok, String.t(), stock_action(), map()} | :error
  def sessions_action(state, event) do
    case resolve(state, event) do
      {:sessions, action, target, context} -> {:ok, action, target, context}
      _unoffered -> :error
    end
  end

  @spec resolve_sessions(State.t(), stock_target(), wire_action()) ::
          {:sessions, String.t(), stock_action(), map()} | :error
  defp resolve_sessions(state, target, event) do
    sidebar = SessionsSidebarWorkflow.state(state)

    with %{id: "sessions"} <- Sidebar.active_left(state),
         {offer, action, row, wire} <- input(event),
         {:ok, control, stock_target} <- stock_action(sidebar, target, offer, action, row),
         {:ok, context} <- enabled_wire_context(wire, action, control, row) do
      context =
        Map.merge(context, %{origin: :surface, item_id: stock_target.item_id, offer: offer})

      {:sessions, action, stock_target, context}
    else
      _unoffered -> :error
    end
  end

  @spec stock_action(
          MingaEditor.State.SessionsSidebar.t(),
          stock_target(),
          pos_integer(),
          String.t(),
          non_neg_integer()
        ) :: {:ok, control() | nil, stock_action()} | :error
  defp stock_action(%{visible?: true, offer: offer}, %{offer: offer} = target, offer, action, row)
       when offer > 0, do: stock_control(target, action, row)

  defp stock_action(
         %{visible?: true, filter_open?: true, filter_offer: offer},
         target,
         offer,
         action,
         0
       )
       when action in @filter_actions and is_integer(offer) and offer > 0 do
    case retained_filter(target, offer) do
      {^offer, controls} -> stock_control(%{target | controls: controls, banner: nil}, action, 0)
      nil -> :error
    end
  end

  defp stock_action(_sidebar, _target, _offer, _action, _row), do: :error

  @spec stock_control(stock_target(), String.t(), non_neg_integer()) ::
          {:ok, control() | nil, stock_action()} | :error
  defp stock_control(%{banner: {action, key}}, action, 0),
    do: {:ok, nil, %{item_id: key, approval: nil, row_id: 0}}

  defp stock_control(
         %{selected: selected, controls: %{"open_split_menu" => %{kind: :footer}}},
         "open_split_menu",
         0
       )
       when selected > 0,
       do: :error

  defp stock_control(%{controls: controls}, action, 0) do
    case Map.fetch(controls, action) do
      {:ok, control} -> {:ok, control, %{item_id: nil, approval: nil, row_id: 0}}
      :error -> :error
    end
  end

  defp stock_control(_target, "close", _row), do: :error

  defp stock_control(%{rows: rows, controls: controls, selected: selected}, action, row) do
    with %{item_id: item_id, approval: approval, actions: actions} <- Map.get(rows, row),
         {:ok, control} <- row_control(actions, controls, action, row, selected) do
      {:ok, control, %{item_id: item_id, approval: approval, row_id: row}}
    else
      _unoffered -> :error
    end
  end

  @spec row_control(map(), map(), String.t(), non_neg_integer(), non_neg_integer()) ::
          {:ok, control() | nil} | :error
  defp row_control(actions, controls, action, row, selected) do
    case Map.fetch(actions, action) do
      {:ok, _control} = result ->
        result

      :error
      when action == "open_split_menu" and row == selected and is_map_key(actions, "visit") ->
        case Map.fetch(controls, action) do
          {:ok, %{kind: :footer}} = result -> result
          _unoffered -> :error
        end

      :error ->
        :error
    end
  end

  @spec input(wire_action()) :: {pos_integer(), String.t(), non_neg_integer(), term()}
  defp input({:simple, offer, action, row}), do: {offer, action, row, :simple}

  defp input({:payload, offer, action, row, aux, payload}),
    do: {offer, action, row, {:payload, aux, payload}}

  @spec control(extension_target(), String.t(), non_neg_integer()) ::
          {:ok, control() | nil, String.t() | nil} | :error

  defp control(
         %{selected: selected, controls: %{"open_split_menu" => %{kind: :footer}}},
         "open_split_menu",
         0
       )
       when selected > 0,
       do: :error

  defp control(%{controls: controls}, action, 0) do
    case Map.fetch(controls, action) do
      {:ok, control} -> {:ok, control, nil}
      :error -> :error
    end
  end

  defp control(%{rows: rows, controls: controls, selected: selected}, action, row)
       when row > 0 and row <= tuple_size(rows) do
    {item_id, actions} = elem(rows, row - 1)

    case row_control(actions, controls, action, row, selected) do
      {:ok, control} -> {:ok, control, item_id}
      :error -> :error
    end
  end

  defp control(_target, _action, _row), do: :error

  @spec enabled?(control() | nil) :: boolean()
  defp enabled?(nil), do: true
  defp enabled?(control), do: Bitwise.band(control.flags, StructuredList.control_disabled()) == 0

  @spec enabled_wire_context(term(), String.t(), control() | nil, non_neg_integer()) ::
          {:ok, map()} | :error
  defp enabled_wire_context(wire, action, control, row) do
    if enabled?(control), do: wire_context(wire, action, control, row), else: :error
  end

  @spec wire_context(term(), String.t(), control() | nil, non_neg_integer()) ::
          {:ok, map()} | :error
  defp wire_context({:payload, 0, payload}, "set_query", %{kind: :filter}, 0) do
    if PublicationValidation.text?(payload),
      do: {:ok, %{payload: payload, aux_id: 0}},
      else: :error
  end

  defp wire_context(:simple, "set_query", _control, _row), do: :error
  defp wire_context(:simple, _action, _control, _row), do: {:ok, %{}}
  defp wire_context(_wire, _action, _control, _row), do: :error

  @doc "Closes the Editor-selected replacement through its usual action advice."
  @spec close_active(State.t(), String.t()) :: State.t()
  def close_active(%State{} = state, id) do
    target = View.by_id(state, id).offered

    case target do
      %{slot: %{value: %{id: ^id}}} ->
        context = %{sidebar_id: id, row_id: 0}
        Dispatch.run(state, target.advice_slot, "close", context, &close(&1, target, context))

      _unavailable ->
        state
    end
  end

  @spec close(State.t(), extension_target(), map()) :: State.t()
  defp close(state, %{slot: slot, advice_slot: advice_slot}, context) do
    case Publication.close_sidebar(
           slot.origin,
           {slot.key, slot.revision},
           advice_slot,
           &Entry.set_visible(&1, false)
         ) do
      {:ok, %{value: %{notify_on_close?: true}} = hidden} ->
        state |> View.capture() |> invoke({:closed, hidden}, "close", context)

      {:ok, _hidden} ->
        View.capture(state)

      {:error, _stale} ->
        state
    end
  end

  @spec invoke(State.t(), Publication.slot() | {:closed, Publication.slot()}, String.t(), map()) ::
          State.t()
  defp invoke(state, slot, action, context) do
    case Sidebar.invoke_bound(slot, state, action, context) do
      {:ok, changed} -> View.capture(changed)
      _unhandled -> state
    end
  end
end
