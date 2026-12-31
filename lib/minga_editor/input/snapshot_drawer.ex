defmodule MingaEditor.Input.SnapshotDrawer do
  @moduledoc "Routes keys and paste to the visible snapshot drawer when it owns focus."

  @behaviour MingaEditor.Input.Handler

  alias MingaEditor.FocusOwner
  alias MingaEditor.Input
  alias MingaEditor.Input.Handler
  alias MingaEditor.Input.SnapshotDrawer.KeyBinding
  alias MingaEditor.Shell.Traditional.{GroupedDrawer, SnapshotDrawer}
  alias MingaEditor.State

  @impl true
  @spec handle_key(State.t(), non_neg_integer(), non_neg_integer()) :: Handler.result()
  def handle_key(state, cp, mods) do
    case focused_handler(state) do
      nil ->
        {:passthrough, state}

      handler ->
        if Input.key_sequence_pending?(state),
          do: {:passthrough, state},
          else: handler.handle_key(state, cp, mods)
    end
  end

  @doc "Runs a native key against its archived projection, after modal and pending key owners."
  @spec handle_native_key(
          State.t(),
          non_neg_integer(),
          non_neg_integer(),
          KeyBinding.displayed()
        ) :: Handler.result()
  def handle_native_key(state, cp, mods, :legacy), do: handle_key(state, cp, mods)

  def handle_native_key(state, cp, mods, witness) do
    if Input.key_sequence_pending?(state),
      do: {:passthrough, state},
      else: native_key(state, cp, mods, witness)
  end

  @spec native_key(State.t(), non_neg_integer(), non_neg_integer(), KeyBinding.displayed()) ::
          Handler.result()
  defp native_key(state, cp, mods, :unknown) do
    if KeyBinding.ambiguous?(cp, mods), do: {:handled, state}, else: {:passthrough, state}
  end

  defp native_key(state, _cp, _mods, :unowned), do: {:passthrough, state}

  defp native_key(state, cp, mods, %KeyBinding{} = witness) do
    intent =
      if GroupedDrawer.awaited_key(state),
        do: :same_selection,
        else: KeyBinding.intent(witness, cp, mods)

    case intent do
      {:action, offer, action, row} ->
        if FocusOwner.derive(state).surface == :snapshot_drawer,
          do: {:handled, SnapshotDrawer.click(state, offer, action, row)},
          else: {:handled, state}

      :same_selection ->
        route_same_presentation(state, witness, cp, mods)

      :miss ->
        {:handled, state}
    end
  end

  @spec route_same_presentation(State.t(), KeyBinding.t(), non_neg_integer(), non_neg_integer()) ::
          Handler.result()
  defp route_same_presentation(state, witness, cp, mods) do
    case SnapshotDrawer.shown(state) do
      %SnapshotDrawer{model: %{offer: offer, selected_id: selected}, data: data}
      when offer == witness.offer ->
        if FocusOwner.derive(state).surface == :snapshot_drawer and
             not Map.get(data, :query_active?, false) and
             (selected == witness.selected_id or KeyBinding.navigation?(cp, mods)) do
          handle_key(state, cp, mods)
        else
          {:handled, state}
        end

      _retired ->
        if KeyBinding.ambiguous?(cp, mods), do: {:handled, state}, else: {:passthrough, state}
    end
  end

  @impl true
  @spec handle_paste(State.t(), String.t()) :: Handler.result()
  def handle_paste(state, text) do
    case focused_handler(state) do
      nil -> {:passthrough, state}
      handler -> handler.handle_paste(state, text)
    end
  end

  @spec focused_handler(State.t()) :: module() | nil
  defp focused_handler(state) do
    with %SnapshotDrawer{descriptor: descriptor} <- SnapshotDrawer.shown(state),
         %{surface: :snapshot_drawer} <- FocusOwner.derive(state) do
      descriptor.input_handler()
    else
      _unfocused -> nil
    end
  end
end
