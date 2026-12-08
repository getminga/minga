defmodule MingaEditor.Control do
  @moduledoc """
  Frontend-agnostic editor control boundary for bounded inspection and exact navigation.

  Provides scope-bound opaque target tokens and shell/window/picker queries shared
  by `MingaEditor.Control.Inspect` and `MingaEditor.Control.Navigate`.
  """

  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.ActMenu
  alias MingaEditor.Shell.Traditional.ActMenuWorkflow
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.ModalOverlay.Picker, as: PickerPayload
  alias MingaEditor.State.Picker
  alias MingaEditor.State.Tab
  alias MingaEditor.State.Tab.Context, as: TabContext
  alias MingaEditor.State.TabBar
  alias MingaEditor.State.Windows
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.Window

  @typedoc "Active picker surface: either the picker item list or a nested action menu."
  @type picker_surface ::
          :items | {:menu, ActMenu.t(), Minga.RenderModel.UI.ActMenu.t(), Item.t()}

  @doc "Returns a scope-bound opaque 64-bit semantic token safe for JSON string transport."
  @spec token(String.t(), atom(), [term()]) :: non_neg_integer()
  def token(scope_id, kind, parts)
      when is_binary(scope_id) and is_atom(kind) and is_list(parts) do
    encoded = :erlang.term_to_binary({scope_id, kind, parts})
    <<value::unsigned-64, _rest::binary>> = :crypto.hash(:sha256, encoded)
    value
  end

  @doc "Returns the opaque token for a tab."
  @spec tab_token(String.t(), Tab.id()) :: non_neg_integer()
  def tab_token(scope_id, tab_id), do: token(scope_id, :tab, [tab_id])

  @doc "Returns the opaque token for a pane within a tab, bound to its current content identity."
  @spec pane_token(String.t(), Tab.id(), Window.t()) :: non_neg_integer()
  def pane_token(scope_id, tab_id, %Window{} = window) do
    token(scope_id, :pane, [tab_id, window.id, window_content_identity(scope_id, window)])
  end

  @doc "Returns the opaque token for a buffer process."
  @spec buffer_id(String.t(), pid()) :: non_neg_integer()
  def buffer_id(scope_id, buffer) when is_pid(buffer) do
    token(scope_id, :buffer, [inspect(buffer)])
  end

  @doc "Returns the opaque token for a picker generation and surface."
  @spec picker_token(String.t(), pos_integer(), picker_surface()) :: non_neg_integer()
  def picker_token(scope_id, generation, :items), do: token(scope_id, :picker, [generation])

  def picker_token(scope_id, generation, {:menu, _menu, %{id: offer}, _item}),
    do: token(scope_id, :picker, [generation, offer])

  @doc "Returns the content identity term included in pane tokens and revision hashes."
  @spec window_content_identity(String.t(), Window.t()) :: term()
  def window_content_identity(scope_id, %Window{content: {:buffer, buffer}}),
    do: {:buffer, buffer_id(scope_id, buffer)}

  def window_content_identity(_scope_id, %Window{content: content}), do: content

  @doc "Returns the shell's tab bar when the active shell supports tabs."
  @spec tab_bar(EditorState.t()) :: TabBar.t() | nil
  def tab_bar(%EditorState{shell_runtime: runtime}) do
    case Runtime.state(runtime) do
      %TraditionalState{} = shell_state -> TraditionalState.tab_bar(shell_state)
      _other -> nil
    end
  end

  @doc "Returns the active tab ID from a tab bar, or nil."
  @spec active_tab_id(TabBar.t() | nil) :: Tab.id() | nil
  def active_tab_id(%TabBar{active_id: id}), do: id
  def active_tab_id(nil), do: nil

  @doc "Returns the windows structure for a tab (live workspace windows for the active tab, snapshot for background tabs)."
  @spec windows_for_tab(EditorState.t(), Tab.t(), Tab.id() | nil) :: Windows.t() | nil
  def windows_for_tab(state, %Tab{id: id}, id), do: state.workspace.windows

  def windows_for_tab(_state, %Tab{context: %TabContext{windows: windows}}, _active_id),
    do: windows

  @doc "Returns the currently open picker state, or `{:error, :picker_not_open}`."
  @spec current_picker(EditorState.t()) :: {:ok, Picker.t()} | {:error, :picker_not_open}
  def current_picker(%EditorState{
        shell_runtime: %{state: %{modal: {:picker, %PickerPayload{picker_ui: picker_state}}}}
      }),
      do: {:ok, picker_state}

  def current_picker(%EditorState{}), do: {:error, :picker_not_open}

  @doc "Returns the active picker surface (`:items` or an open action menu)."
  @spec picker_surface(EditorState.t()) :: picker_surface()
  def picker_surface(state) do
    with menu when menu != nil <- ActMenuWorkflow.current(state),
         {:picker, {_generation, _activation, _edit_seq, %Item{} = item, _matches}} <-
           ActMenu.source(menu) do
      {:menu, menu, ActMenu.model(menu), item}
    else
      _other -> :items
    end
  end
end
