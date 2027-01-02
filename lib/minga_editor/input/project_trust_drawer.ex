defmodule MingaEditor.Input.ProjectTrustDrawer do
  @moduledoc """
  Claims navigation and trust actions while the Project Trust bottom drawer has the keyboard.

  `SPC` (the leader), `:` (the command line in normal mode), and modified chords pass through; unbound single keys are swallowed so typing never edits the buffer above the drawer.
  """

  @behaviour MingaEditor.Input.Handler

  alias Minga.Editing
  alias Minga.Keymap
  alias MingaEditor.Input
  alias MingaEditor.Input.SnapshotDrawer.KeyBinding
  alias MingaEditor.Shell.Traditional.ProjectTrustDrawerWorkflow, as: Drawer
  alias MingaEditor.State

  @ctrl 0x02

  @impl true
  @spec handle_key(State.t(), non_neg_integer(), non_neg_integer()) :: Input.Handler.result()
  def handle_key(state, cp, mods) do
    mode = Editing.binding_state(state)

    case resolve_key(mode, {cp, mods}, state.interaction.keymap_server) do
      {:command, _} = resolution -> dispatch_resolved(state, resolution)
      :not_found -> unbound(state, cp, mods, mode)
    end
  end

  @impl true
  @spec handle_paste(State.t(), String.t()) :: Input.Handler.result()
  def handle_paste(state, _text), do: {:handled, state}

  @doc "Turns a resolved key into an action on the archived presentation."
  @spec native_intent(KeyBinding.t(), Keymap.Scope.resolve_result() | nil) :: KeyBinding.intent()
  def native_intent(_binding, {:command, command} = resolution)
      when command in [:next, :previous] do
    {:scoped, :navigation, resolution}
  end

  def native_intent(_binding, {:command, command} = resolution)
      when command in [:trust, :revoke, :close] do
    {:scoped, :selection, resolution}
  end

  def native_intent(_binding, :not_found), do: :unbound
  def native_intent(_binding, nil), do: :miss

  @doc "Resolves Project Trust drawer navigation and action keys."
  @spec resolve_key(atom(), Keymap.Bindings.key(), Keymap.server()) ::
          {:command, :next | :previous | :trust | :revoke | :close} | :not_found
  def resolve_key(_mode, {cp, 0}, _keymap_server) when cp in [?j, 57_353, 0xF701],
    do: {:command, :next}

  def resolve_key(_mode, {cp, 0}, _keymap_server) when cp in [?k, 57_352, 0xF700],
    do: {:command, :previous}

  def resolve_key(_mode, {cp, @ctrl}, _keymap_server) when cp in [?j, ?n],
    do: {:command, :next}

  def resolve_key(_mode, {cp, @ctrl}, _keymap_server) when cp in [?k, ?p],
    do: {:command, :previous}

  def resolve_key(_mode, {?t, 0}, _keymap_server), do: {:command, :trust}
  def resolve_key(_mode, {?r, 0}, _keymap_server), do: {:command, :revoke}
  def resolve_key(_mode, {cp, 0}, _keymap_server) when cp in [?q, 27], do: {:command, :close}
  def resolve_key(_mode, _key, _keymap_server), do: :not_found

  @doc "Runs an already-resolved Project Trust drawer command."
  @spec dispatch_resolved(State.t(), {:command, :next | :previous | :trust | :revoke | :close}) ::
          Input.Handler.result()
  def dispatch_resolved(state, {:command, :next}), do: {:handled, Drawer.move(state, :next)}

  def dispatch_resolved(state, {:command, :previous}),
    do: {:handled, Drawer.move(state, :previous)}

  def dispatch_resolved(state, {:command, :trust}),
    do: {:handled, Drawer.trust_from_key(state)}

  def dispatch_resolved(state, {:command, :revoke}), do: {:handled, Drawer.revoke(state)}
  def dispatch_resolved(state, {:command, :close}), do: {:handled, Drawer.close(state)}

  @spec unbound(State.t(), non_neg_integer(), non_neg_integer(), atom()) ::
          Input.Handler.result()
  defp unbound(state, ?:, 0, :normal), do: {:passthrough, state}
  defp unbound(state, ?\s, 0, mode) when mode in [:normal, :cua], do: {:passthrough, state}

  defp unbound(state, cp, 0, mode) when mode in [:normal, :cua] and cp != ?\s,
    do: {:handled, state}

  defp unbound(state, _cp, 0, _mode), do: {:handled, state}
  defp unbound(state, _cp, _mods, _mode), do: {:passthrough, state}
end
