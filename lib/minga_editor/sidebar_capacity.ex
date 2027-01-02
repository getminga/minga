defmodule MingaEditor.SidebarCapacity do
  @moduledoc "Pre-sidebar geometry evidence for one acknowledged native layout."

  alias MingaEditor.Extension.Sidebar.View
  alias MingaEditor.State

  @enforce_keys [:context, :root]
  defstruct [:context, :root, :slots, sequence: 0, acknowledged?: false]

  @type context :: {pos_integer(), pos_integer()}
  @type t :: %__MODULE__{
          context: context(),
          root: term(),
          slots: nil | 0..2,
          sequence: non_neg_integer(),
          acknowledged?: boolean()
        }

  @spec connect(State.t()) :: State.t()
  def connect(state) do
    install(state, %__MODULE__{context: {unique(), unique()}, root: root(state)})
  end

  @spec reconcile(State.t()) :: State.t()
  def reconcile(%{extension_surfaces: %{sidebar_view: %{layout: nil}}} = state), do: state

  def reconcile(state) do
    layout = state.extension_surfaces.sidebar_view.layout
    root = root(state)

    if layout.root == root do
      state
    else
      {token, _epoch} = layout.context
      install(state, %__MODULE__{context: {token, unique()}, root: root})
    end
  end

  @spec acknowledge(State.t(), context()) :: State.t()
  def acknowledge(state, context) do
    case state.extension_surfaces.sidebar_view.layout do
      %{context: ^context} = layout -> install(state, %{layout | acknowledged?: true})
      _retired -> state
    end
  end

  @spec observe(State.t(), tuple()) :: :stale | {:accepted, State.t()}
  def observe(state, {:sidebar_capacity, token, epoch, sequence, slots}) do
    case state.extension_surfaces.sidebar_view.layout do
      %{context: {^token, ^epoch}, acknowledged?: true, sequence: prior} = layout
      when is_integer(sequence) and sequence > prior and slots in 0..2 ->
        next = install(state, %{layout | slots: slots, sequence: sequence})
        {:accepted, View.capture(next)}

      _stale ->
        :stale
    end
  end

  @spec wrap(State.t(), term()) :: term()
  def wrap(state, binding) do
    case state.extension_surfaces.sidebar_view.layout do
      nil -> binding
      %{context: context} -> {:sidebar_layout, context, binding}
    end
  end

  @spec unwrap(term()) :: term()
  def unwrap({:sidebar_layout, _, binding}), do: binding
  def unwrap(binding), do: binding

  @spec attach([binary()], term()) :: [binary()]
  def attach([begin | commands], {:sidebar_layout, context, _binding}) do
    [begin, Minga.Frontend.Adapter.GUI.SidebarLayoutEncoder.encode(context) | commands]
  end

  def attach(commands, _binding), do: commands

  @spec fit(t() | nil, boolean(), boolean()) :: {boolean(), boolean()}
  def fit(nil, _, _), do: {true, true}
  def fit(%{slots: 2}, _, _), do: {true, true}

  def fit(%{slots: 1}, left?, right_target?) do
    right? = right_target? or not left?
    {not right?, right?}
  end

  def fit(_, _, _), do: {false, false}

  defp install(state, layout) do
    view = state.extension_surfaces.sidebar_view
    State.install_sidebar_view(state, %{view | layout: layout})
  end

  defp root(state) do
    {MingaEditor.Shell.Runtime.identity(state.shell_runtime), state.workspace.windows.tree}
  end

  defp unique, do: System.unique_integer([:positive, :monotonic])
end
