defmodule MingaEditor.Input.SnapshotDrawer do
  @moduledoc "Routes keys and paste to the visible snapshot drawer when it owns focus."

  @behaviour MingaEditor.Input.Handler

  alias Minga.Editing
  alias MingaEditor.FocusOwner
  alias MingaEditor.Input
  alias MingaEditor.Input.Handler
  alias MingaEditor.Input.SnapshotDrawer.KeyBinding
  alias MingaEditor.Shell.Traditional.{GroupedDrawer, NoticeWorkflow, SnapshotDrawer}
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
  # Unverified restarts refuse unsequenced keys; active sequences pass through above.
  defp native_key(state, _cp, _mods, :unknown) do
    {:handled,
     NoticeWorkflow.publish(
       state,
       "Key not accepted yet; waiting for display focus after restart"
     )}
  end

  defp native_key(state, _cp, _mods, :unowned), do: {:passthrough, state}

  defp native_key(state, cp, mods, %KeyBinding{} = witness) do
    case focused_drawer(state) do
      %SnapshotDrawer{data: %{query_active?: true}} ->
        act(state, KeyBinding.filter_key(witness, cp, mods))

      %SnapshotDrawer{} = drawer ->
        presented_key(state, drawer, witness, cp, mods)

      nil ->
        missing_drawer_key(state, witness, cp, mods)
    end
  end

  @spec presented_key(
          State.t(),
          SnapshotDrawer.t(),
          KeyBinding.t(),
          non_neg_integer(),
          non_neg_integer()
        ) ::
          Handler.result()
  defp presented_key(state, drawer, witness, cp, mods) do
    intent =
      if GroupedDrawer.awaited_key(state),
        do: :same_selection,
        else: KeyBinding.intent(witness, cp, mods)

    case intent do
      :same_selection -> route_same_presentation(state, drawer, witness, cp, mods)
      :unbound -> retired_key(state, witness, cp, mods)
      {:scoped, _, _} = scoped -> route_scoped(state, drawer, witness, scoped)
      action -> act(state, action)
    end
  end

  @spec route_scoped(State.t(), SnapshotDrawer.t(), KeyBinding.t(), KeyBinding.scoped_intent()) ::
          Handler.result()
  defp route_scoped(
         state,
         drawer,
         %KeyBinding{policy: {:scoped, handler}} = witness,
         {:scoped, target, resolution}
       ) do
    if drawer.model.offer == witness.offer and
         (target == :navigation or KeyBinding.same_selection?(witness, drawer.model)) do
      handler.dispatch_resolved(state, resolution)
    else
      {:handled, state}
    end
  end

  @spec act(State.t(), KeyBinding.executable_intent()) :: Handler.result()
  defp act(state, {:action, offer, action, row}),
    do: {:handled, SnapshotDrawer.click(state, offer, action, row)}

  defp act(state, :miss), do: {:handled, state}

  @spec route_same_presentation(
          State.t(),
          SnapshotDrawer.t(),
          KeyBinding.t(),
          non_neg_integer(),
          non_neg_integer()
        ) ::
          Handler.result()
  defp route_same_presentation(state, drawer, witness, cp, mods) do
    if drawer.model.offer == witness.offer and same_key_target?(drawer, witness, cp, mods) do
      drawer.descriptor.input_handler().handle_key(state, cp, mods)
    else
      retired_key(state, witness, cp, mods)
    end
  end

  @spec same_key_target?(SnapshotDrawer.t(), KeyBinding.t(), non_neg_integer(), non_neg_integer()) ::
          boolean()
  defp same_key_target?(drawer, %KeyBinding{policy: {:scoped, _}} = witness, _cp, _mods),
    do: KeyBinding.same_selection?(witness, drawer.model)

  defp same_key_target?(drawer, witness, cp, mods),
    do: drawer.model.selected_id == witness.selected_id or KeyBinding.navigation?(cp, mods)

  @spec retired_key(State.t(), KeyBinding.t(), non_neg_integer(), non_neg_integer()) ::
          Handler.result()
  defp retired_key(state, witness, cp, mods) do
    if KeyBinding.owns_key?(witness, cp, mods), do: {:handled, state}, else: {:passthrough, state}
  end

  @spec missing_drawer_key(State.t(), KeyBinding.t(), non_neg_integer(), non_neg_integer()) ::
          Handler.result()
  defp missing_drawer_key(state, %KeyBinding{restarted?: true} = witness, ?\s, 0) do
    if not KeyBinding.owns_key?(witness, ?\s, 0) and Editing.binding_state(state) == :normal do
      {:passthrough, state}
    else
      {:handled, NoticeWorkflow.publish(state, "Key not accepted; its drawer is no longer open")}
    end
  end

  defp missing_drawer_key(state, %KeyBinding{restarted?: true}, _cp, _mods) do
    {:handled, NoticeWorkflow.publish(state, "Key not accepted; its drawer is no longer open")}
  end

  defp missing_drawer_key(state, witness, cp, mods) do
    if KeyBinding.owns_key?(witness, cp, mods) or
         Editing.binding_state(state) not in [:normal, :cua] do
      {:handled, NoticeWorkflow.publish(state, "Key not accepted; its drawer is no longer open")}
    else
      {:passthrough, state}
    end
  end

  @doc "Routes a native paste against its archived projection after overlay owners pass."
  @spec handle_native_paste(State.t(), String.t(), KeyBinding.displayed()) :: Handler.result()
  def handle_native_paste(state, text, witness) when witness in [:legacy, :unowned],
    do: handle_paste(state, text)

  def handle_native_paste(state, _text, :unknown) do
    {:handled,
     NoticeWorkflow.publish(
       state,
       "Key not accepted yet; waiting for display focus after restart"
     )}
  end

  def handle_native_paste(state, text, %KeyBinding{}) do
    case focused_handler(state) do
      nil ->
        {:handled,
         NoticeWorkflow.publish(state, "Key not accepted; its drawer is no longer open")}

      handler ->
        handler.handle_paste(state, text)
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

  @doc "Whether the presented snapshot drawer matching `offer` currently owns focus."
  @spec focused_offer?(State.t(), term()) :: boolean()
  def focused_offer?(state, offer) do
    case focused_drawer(state) do
      %SnapshotDrawer{model: %{offer: ^offer}} -> true
      _other -> false
    end
  end

  @doc "Whether the presented snapshot drawer currently owns focus for `filter_offer`."
  @spec focused_filter_offer?(State.t(), pos_integer()) :: boolean()
  def focused_filter_offer?(state, filter_offer) do
    case focused_drawer(state) do
      %SnapshotDrawer{filter_offer: ^filter_offer} -> true
      _other -> false
    end
  end

  @doc "Whether a witnessed document Edit action may proceed under the current drawer state."
  @spec admits_gui_action?(State.t(), KeyBinding.t()) :: boolean()
  def admits_gui_action?(state, %KeyBinding{offer: offer, restarted?: restarted?}) do
    focused_offer?(state, offer) or
      (not restarted? and focused_drawer(state) == nil and FocusOwner.document_keyboard?(state))
  end

  @spec focused_handler(State.t()) :: module() | nil
  defp focused_handler(state) do
    case focused_drawer(state) do
      %SnapshotDrawer{descriptor: descriptor} -> descriptor.input_handler()
      nil -> nil
    end
  end

  @spec focused_drawer(State.t()) :: SnapshotDrawer.t() | nil
  defp focused_drawer(state) do
    with %SnapshotDrawer{} = drawer <- SnapshotDrawer.shown(state),
         %{surface: :snapshot_drawer} <- FocusOwner.derive(state) do
      drawer
    else
      _unfocused -> nil
    end
  end
end
