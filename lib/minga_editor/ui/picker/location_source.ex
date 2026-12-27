defmodule MingaEditor.UI.Picker.LocationSource do
  @moduledoc """
  Picker source for navigating a list of file locations.

  Used by find-references, workspace symbols, call hierarchy, and any
  feature that produces a list of `{file_path, line, col, label}` items.

  The caller opens the picker with a context map containing a `:locations`
  key (list of location tuples) and an optional `:title` key.

  ## Usage

      locations = [
        {"/path/to/file.ex", 10, 4, "def my_function(arg)"},
        {"/path/to/other.ex", 25, 8, "  my_function(value)"}
      ]

      PickerUI.open(state, LocationSource, %{locations: locations, title: "References"})
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.Clipboard
  alias MingaEditor.Input.Ordered
  alias MingaEditor.LspLocationNavigation
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.Source

  @impl true
  @spec title() :: String.t()
  def title, do: "Locations"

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
  @spec title(Context.t()) :: String.t()
  def title(%Context{picker_ui: %{context: %{title: title}}})
      when is_binary(title) and title != "",
      do: title

  def title(_ctx), do: title()

  @impl true
  @spec preview?() :: boolean()
  def preview?, do: true

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{picker_ui: %{context: %{locations: locations}}} = ctx)
      when is_list(locations) do
    root = project_root(ctx)
    Enum.map(locations, &format_location(&1, root))
  end

  def candidates(_state), do: []

  @impl true
  @spec on_select(Item.t(), term()) :: term()
  def on_select(
        %Item{id: {path, line, col}, meta: %{lsp_encoding: encoding}},
        state
      )
      when encoding in [:utf8, :utf16, :utf32] do
    open_location(state, path, {line, col}, encoding)
  end

  def on_select(%Item{id: {path, line, col}}, state) do
    open_location(state, path, {line, col}, nil)
  end

  @doc "Standard Act Menu actions for location and search pickers."
  @spec location_actions() :: [Source.action_entry()]
  def location_actions do
    [{"Open", :open}, {"Open in split", :open_split}, {"Copy file:line", :copy_location}]
  end

  @doc "Copies a `file:line` reference to the clipboard and publishes a confirmation notice."
  @spec copy_location(MingaEditor.State.t(), String.t() | nil, pos_integer()) ::
          MingaEditor.State.t()
  def copy_location(state, path, line_1based) when is_binary(path) and is_integer(line_1based) do
    display =
      case MingaEditor.Session.State.project_root(state.workspace) do
        root when is_binary(root) and root != "" -> Path.relative_to(path, root)
        _ -> path
      end

    location = "#{display}:#{line_1based}"
    Clipboard.write_async(location)
    NoticeWorkflow.publish(state, "Copied #{location}")
  end

  def copy_location(state, _path, _line), do: state

  @impl true
  @spec actions(Item.t()) :: [Source.action_entry()]
  def actions(%Item{id: {path, _line, _col}}) when is_binary(path), do: location_actions()
  def actions(_item), do: []

  @impl true
  @spec on_action(term(), Item.t(), MingaEditor.State.t()) :: MingaEditor.State.t()
  def on_action(:open, item, state), do: on_select(item, state)

  def on_action(:open_split, item, state) do
    state
    |> Source.split_vertical_focused()
    |> then(&on_select(item, &1))
  end

  def on_action(:copy_location, %Item{id: {path, line, _col}}, state),
    do: copy_location(state, path, line + 1)

  def on_action(_action, _item, state), do: state

  @impl true
  @spec action_disposition(term(), Item.t()) :: MingaEditor.UI.Picker.Source.action_disposition()
  def action_disposition(:copy_location, _item), do: :stay_open
  def action_disposition(_action, _item), do: :close

  @spec open_location(
          MingaEditor.State.t(),
          String.t(),
          Minga.Buffer.position(),
          Minga.LSP.PositionEncoding.encoding() | nil
        ) :: MingaEditor.State.t()
  defp open_location(state, path, position, encoding) do
    case LspLocationNavigation.jump(state, path, position, encoding) do
      {:ok, state} ->
        state

      {:error, reason, state} ->
        # Moving through the list may try a live preview. Only a failed
        # activation invalidates input that was waiting behind the picker.
        state =
          if state.buffer_lifecycle.buffer_add_context == :preview,
            do: state,
            else: Ordered.picker_failed(state)

        NoticeWorkflow.publish(state, LspLocationNavigation.failure_message(reason))
    end
  end

  # ── Private ────────────────────────────────────────────────────────────────

  @spec format_location(
          {String.t(), non_neg_integer(), non_neg_integer(), String.t()},
          String.t() | nil
        ) :: Item.t()
  defp format_location({path, line, col, label}, root),
    do: format_location({path, line, col, label, %{}}, root)

  @spec format_location(
          {String.t(), non_neg_integer(), non_neg_integer(), String.t(), map()},
          String.t() | nil
        ) :: Item.t()
  defp format_location({path, line, col, label, meta}, root) do
    display_path = shorten_path(path, root)
    line_num = line + 1
    col_num = col + 1

    %Item{
      id: {path, line, col},
      label: "#{display_path}:#{line_num}:#{col_num}",
      description: String.trim(label),
      search_text: "#{path}:#{line_num}:#{col_num}",
      meta: meta
    }
  end

  @spec project_root(Context.t()) :: String.t() | nil
  defp project_root(%Context{picker_ui: %{context: %{project_root: root}}})
       when is_binary(root) or is_nil(root),
       do: root

  defp project_root(%Context{file_tree: %{project_root: root}}) when is_binary(root), do: root
  defp project_root(_ctx), do: Minga.Project.root()

  @spec shorten_path(String.t(), String.t() | nil) :: String.t()
  defp shorten_path(path, nil), do: path
  defp shorten_path(path, root), do: Path.relative_to(path, root)
end
