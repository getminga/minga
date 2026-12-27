defmodule MingaEditor.UI.Picker.JumpListSource do
  @moduledoc """
  Picker source for the jump list (`SPC s j`).

  Lists the places jumps started from, newest first, with the line's text. The row the `⌃O` / `⌃I` walk is at is marked current. Picking a row jumps there and moves the walk to it, so `⌃O` and `⌃I` continue from the picked place.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.Buffer
  alias MingaEditor.Commands.Marks
  alias MingaEditor.Editing
  alias MingaEditor.JumpList
  alias MingaEditor.PickerUI
  alias MingaEditor.State
  alias MingaEditor.State.Picker, as: PickerState
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.LocationSource
  alias MingaEditor.UI.Picker.Source

  @doc "Opens the jump picker for the focused buffer pane."
  @spec open(State.t()) :: State.t()
  def open(state) do
    case Source.capture_origin(state) do
      nil ->
        state

      origin ->
        PickerUI.open(state, __MODULE__, %{origin: origin, history: Editing.jump_list(state)})
    end
  end

  @impl true
  @spec title() :: String.t()
  def title, do: "Jump list"

  @impl true
  @spec row_layout() :: Source.row_layout()
  def row_layout, do: :aligned_rail

  @impl true
  @spec label_style() :: Source.label_style()
  def label_style, do: :monospaced

  @impl true
  @spec confirm_word() :: String.t()
  def confirm_word, do: "jump"

  @impl true
  @spec opens_in_window?() :: boolean()
  def opens_in_window?, do: true

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{
        picker_ui: %{context: %{origin: origin, history: %JumpList{} = jump_list}},
        buffers: buffers
      }) do
    {entries, walk_index} = JumpList.entries(jump_list)
    open = MapSet.new(buffers.list)

    entries
    |> Enum.with_index()
    |> Enum.filter(fn {{buffer, _pos}, _index} -> MapSet.member?(open, buffer) end)
    |> Enum.reverse()
    |> Enum.map(fn {entry, index} -> item(origin, entry, index == walk_index) end)
  end

  def candidates(_context), do: []

  @impl true
  @spec on_select(Item.t(), term()) :: term()
  def on_select(%Item{id: {origin, entry}}, state) do
    if Source.origin_focused?(state, origin), do: Marks.jump_to_entry(state, entry), else: state
  end

  def on_select(_item, state), do: state

  @impl true
  @spec on_open_split(Item.t(), term()) :: term()
  def on_open_split(%Item{id: {_origin, {buffer, position}}}, state) when is_pid(buffer) do
    if buffer in state.workspace.buffers.list and Process.alive?(buffer) do
      state =
        MingaEditor.BufferActivation.activate(
          state,
          MingaEditor.State.Buffers.switch_to_pid(state.workspace.buffers, buffer),
          record_jump?: false
        )

      :ok = Buffer.move_to(buffer, position)
      MingaEditor.WindowFocus.remember_active_cursor(state)
    else
      state
    end
  end

  def on_open_split(_item, state), do: state

  @impl true
  @spec actions(Item.t()) :: [Source.action_entry()]
  def actions(%Item{id: {_origin, {_buffer, {_line, _col}}}}),
    do: LocationSource.location_actions()

  def actions(_item), do: []

  @impl true
  @spec on_action(term(), Item.t(), term()) :: term()
  def on_action(:open, item, state), do: on_select(item, state)

  def on_action(:open_split, %Item{id: {origin, _entry}} = item, state) do
    if Source.origin_focused?(state, origin) do
      state
      |> Source.split_vertical_focused()
      |> then(&on_open_split(item, &1))
    else
      state
    end
  end

  def on_action(:copy_location, %Item{id: {_origin, {buffer, {line, _col}}}}, state) do
    path = buffer_path_or_name(buffer)
    LocationSource.copy_location(state, path, line + 1)
  end

  def on_action(_action, _item, state), do: state

  @impl true
  @spec action_disposition(term(), Item.t()) :: Source.action_disposition()
  def action_disposition(action, item), do: LocationSource.action_disposition(action, item)

  @spec buffer_path_or_name(pid()) :: String.t() | nil
  defp buffer_path_or_name(buffer) do
    Buffer.file_path(buffer) || Buffer.buffer_name(buffer)
  catch
    :exit, _ -> nil
  end

  @spec item(PickerState.origin(), JumpList.entry(), boolean()) :: Item.t()
  defp item(origin, {buffer, {line, col}} = entry, active?) do
    {display_name, full_name} = buffer_names(buffer)
    location = "#{line + 1}:#{col + 1}"

    %Item{
      id: {origin, entry},
      label: "#{display_name}:#{location}",
      description: line_text(buffer, line),
      search_text: "#{full_name}:#{location}",
      active: active?
    }
  end

  @spec buffer_names(pid()) :: {String.t(), String.t()}
  defp buffer_names(buffer) do
    case Buffer.file_path(buffer) do
      nil ->
        name = Buffer.buffer_name(buffer) || "[No Name]"
        {name, name}

      path ->
        {Path.basename(path), path}
    end
  catch
    :exit, _ -> {"[closed]", "[closed]"}
  end

  @spec line_text(pid(), non_neg_integer()) :: String.t()
  defp line_text(buffer, line) do
    case Buffer.lines(buffer, line, 1) do
      [text | _] -> String.trim(text)
      _ -> ""
    end
  catch
    :exit, _ -> ""
  end
end
