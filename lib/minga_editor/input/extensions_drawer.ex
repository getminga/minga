defmodule MingaEditor.Input.ExtensionsDrawer do
  @moduledoc """
  Claims navigation and action keys while the Extensions bottom drawer has the keyboard.

  Keys resolve through the `:extensions` keymap scope (`Minga.Keymap.Scope.Extensions`), including the two-key `g.` Act Menu binding. `SPC` (the leader), `:` (the command line), and modified chords pass through; any other unbound single key is swallowed so typing never edits the buffer above the drawer.
  """

  @behaviour MingaEditor.Input.Handler

  alias Minga.{Editing, Keymap}
  alias MingaEditor.Input
  alias MingaEditor.Input.SnapshotDrawer.KeyBinding
  alias MingaEditor.Shell.Traditional.ExtensionsDrawerWorkflow, as: Drawer
  alias MingaEditor.State

  @displayed_actions %{
    extensions_close: {:control, "close"},
    extensions_activate: :primary,
    extensions_output: {:row, "output"},
    extensions_retry: {:row, "retry_extension"},
    extensions_update: {:row, "update_extension"},
    extensions_config: {:control, "config"},
    extensions_filter_all: {:control, "filter_all"},
    extensions_filter_installing: {:control, "filter_installing"},
    extensions_filter_failed: {:control, "filter_failed"},
    extensions_act_menu: :row_menu
  }

  @impl true
  @spec handle_key(State.t(), non_neg_integer(), non_neg_integer()) :: Input.Handler.result()
  def handle_key(state, cp, mods) do
    mode = Editing.binding_state(state)
    prefix = Drawer.awaited_key(state)
    state = if prefix, do: Drawer.await_key(state, nil), else: state

    case resolve(state, prefix, mode, {cp, mods}) do
      :not_found -> unbound(state, cp, mods, mode)
      resolution -> dispatch_resolved(state, resolution)
    end
  end

  @impl true
  @spec handle_paste(State.t(), String.t()) :: Input.Handler.result()
  def handle_paste(state, _text), do: {:handled, state}

  @doc "Turns the already-resolved Extensions command into an action on the archived presentation."
  @spec native_intent(KeyBinding.t(), Keymap.Scope.resolve_result() | nil) :: KeyBinding.intent()
  def native_intent(binding, {:command, command} = resolution) do
    case Map.fetch(@displayed_actions, command) do
      {:ok, target} ->
        KeyBinding.action(binding, target)

      :error when command in [:extensions_next, :extensions_previous] ->
        {:scoped, :navigation, resolution}

      :error ->
        {:scoped, :selection, resolution}
    end
  end

  def native_intent(_binding, {:prefix, _node} = resolution),
    do: {:scoped, :selection, resolution}

  def native_intent(_binding, :not_found), do: :unbound
  def native_intent(_binding, nil), do: :miss

  @spec resolve(
          State.t(),
          Keymap.Bindings.node_t() | nil,
          atom(),
          {non_neg_integer(), non_neg_integer()}
        ) :: {:prefix, Keymap.Bindings.node_t()} | {:command, atom()} | :not_found
  defp resolve(state, nil, mode, key), do: resolve_key(mode, key, state.interaction.keymap_server)
  defp resolve(_state, prefix, _mode, key), do: Keymap.Bindings.lookup(prefix, key)

  @doc "Resolves an Extensions key with user scope overrides ahead of legacy Ctrl navigation aliases."
  @spec resolve_key(atom(), Keymap.Bindings.key(), Keymap.server()) ::
          Keymap.Scope.resolve_result()
  def resolve_key(mode, key, keymap_server) do
    binding_mode = if mode == :cua, do: :cua, else: :normal

    case Keymap.resolve_scoped_key(:extensions, binding_mode, key, keymap_server: keymap_server) do
      :not_found -> legacy_navigation(key)
      result -> result
    end
  end

  @spec legacy_navigation(Keymap.Bindings.key()) :: {:command, atom()} | :not_found
  defp legacy_navigation({cp, 0x02}) when cp in [?j, ?n], do: {:command, :extensions_next}
  defp legacy_navigation({cp, 0x02}) when cp in [?k, ?p], do: {:command, :extensions_previous}
  defp legacy_navigation(_key), do: :not_found

  @doc "Runs an already resolved Extensions key without consulting the keymap again."
  @spec dispatch_resolved(State.t(), {:prefix, Keymap.Bindings.node_t()} | {:command, atom()}) ::
          Input.Handler.result()
  def dispatch_resolved(state, {:prefix, node}), do: {:handled, Drawer.await_key(state, node)}

  def dispatch_resolved(state, {:command, :extensions_next}),
    do: {:handled, Drawer.move(state, :next)}

  def dispatch_resolved(state, {:command, :extensions_previous}),
    do: {:handled, Drawer.move(state, :previous)}

  def dispatch_resolved(state, {:command, :extensions_activate}),
    do: {:handled, Drawer.activate(state)}

  def dispatch_resolved(state, {:command, :extensions_output}),
    do: {:handled, Drawer.open_output(state)}

  def dispatch_resolved(state, {:command, :extensions_retry}), do: {:handled, Drawer.retry(state)}

  def dispatch_resolved(state, {:command, :extensions_update}),
    do: {:handled, Drawer.update_extension(state)}

  def dispatch_resolved(state, {:command, :extensions_config}),
    do: {:handled, Drawer.open_config(state)}

  def dispatch_resolved(state, {:command, :extensions_filter_all}),
    do: {:handled, Drawer.set_filter(state, :all)}

  def dispatch_resolved(state, {:command, :extensions_filter_installing}),
    do: {:handled, Drawer.set_filter(state, :installing)}

  def dispatch_resolved(state, {:command, :extensions_filter_failed}),
    do: {:handled, Drawer.set_filter(state, :failed)}

  def dispatch_resolved(state, {:command, :extensions_cycle_filter}),
    do: {:handled, Drawer.cycle_filter(state)}

  def dispatch_resolved(state, {:command, :extensions_act_menu}),
    do: {:handled, Drawer.open_act_menu(state, :selected)}

  def dispatch_resolved(state, {:command, :extensions_close}), do: {:handled, Drawer.close(state)}

  def dispatch_resolved(state, {:command, command}),
    do: {:handled, MingaEditor.Commands.execute(state, command)}

  @spec unbound(State.t(), non_neg_integer(), non_neg_integer(), atom()) :: Input.Handler.result()
  defp unbound(state, ?:, 0, :normal), do: {:passthrough, state}
  defp unbound(state, _cp, _mods, mode) when mode not in [:normal, :cua], do: {:handled, state}
  defp unbound(state, cp, 0, _mode) when cp != ?\s, do: {:handled, state}
  defp unbound(state, _cp, _mods, _mode), do: {:passthrough, state}
end
