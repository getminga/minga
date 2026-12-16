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

  @buffer_target_version 1
  @max_buffer_target_sequence 0x0FFF_FFFF

  @typedoc "Active picker surface: either the picker item list or a nested action menu."
  @type picker_surface ::
          :items | {:menu, ActMenu.t(), Minga.RenderModel.UI.ActMenu.t(), Item.t()}

  @typedoc "Decoded buffer target identity carried by a Native IPC or Control buffer id."
  @type buffer_target :: {:exact, non_neg_integer()} | :unsequenced

  @doc "Returns a scope-bound opaque 64-bit semantic token safe for JSON string transport."
  @spec token(String.t(), atom(), [term()]) :: non_neg_integer()
  def token(scope_id, kind, parts)
      when is_binary(scope_id) and is_atom(kind) and is_list(parts) do
    encoded = :erlang.term_to_binary({scope_id, kind, parts})
    <<_top::1, value::63, _rest::bitstring>> = :crypto.hash(:sha256, encoded)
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

  @doc """
  Returns a versioned opaque buffer target encoding both the scope-bound buffer
  tag and the inspected change sequence inside a 64-bit unsigned integer.

  Plain `token/3` values always clear the high bit so versioned opaque targets
  never collide with unsequenced buffer ids. Falls back to `buffer_id/2` only if
  `sequence` exceeds the 28-bit field, in which case callers must supply explicit
  `buffer_sequence`.
  """
  @spec buffer_target_token(String.t(), pid(), non_neg_integer()) :: non_neg_integer()
  def buffer_target_token(scope_id, buffer, sequence)
      when is_binary(scope_id) and is_pid(buffer) and is_integer(sequence) and sequence >= 0 and
             sequence <= @max_buffer_target_sequence do
    tag = buffer_target_tag(scope_id, buffer)
    <<value::unsigned-64>> = <<1::1, @buffer_target_version::3, tag::32, sequence::28>>
    value
  end

  def buffer_target_token(scope_id, buffer, sequence)
      when is_binary(scope_id) and is_pid(buffer) and is_integer(sequence) and sequence >= 0 do
    buffer_id(scope_id, buffer)
  end

  @doc "Decodes a control `buffer_id` and verifies it belongs to `buffer` in `scope_id`."
  @spec decode_buffer_target(String.t(), non_neg_integer(), pid()) ::
          {:ok, buffer_target()} | {:error, :buffer_replaced}
  def decode_buffer_target(scope_id, token, buffer)
      when is_binary(scope_id) and is_integer(token) and token >= 0 and is_pid(buffer) do
    case <<token::unsigned-64>> do
      <<1::1, @buffer_target_version::3, tag::32, sequence::28>> ->
        if tag == buffer_target_tag(scope_id, buffer),
          do: {:ok, {:exact, sequence}},
          else: {:error, :buffer_replaced}

      <<1::1, _unsupported_version::3, _rest::bitstring>> ->
        {:error, :buffer_replaced}

      <<0::1, _plain::63>> ->
        if token == buffer_id(scope_id, buffer),
          do: {:ok, :unsequenced},
          else: {:error, :buffer_replaced}
    end
  end

  def decode_buffer_target(_scope_id, _token, _buffer), do: {:error, :buffer_replaced}

  @spec buffer_target_tag(String.t(), pid()) :: non_neg_integer()
  defp buffer_target_tag(scope_id, buffer) do
    encoded = :erlang.term_to_binary({scope_id, :buffer_target, inspect(buffer)})
    <<tag::unsigned-32, _rest::bitstring>> = :crypto.hash(:sha256, encoded)
    tag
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
