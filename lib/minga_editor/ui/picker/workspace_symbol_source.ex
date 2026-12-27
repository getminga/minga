defmodule MingaEditor.UI.Picker.WorkspaceSymbolSource do
  @moduledoc """
  Picker source for workspace-wide symbol search.

  The language server filters workspace symbols. Each picker query is sent as a `workspace/symbol` request to the first language server attached to the active buffer, and the picker shows the server's rows in the server's order. The picker does not filter them again locally, so a row that the server matched (for example through its container name) stays visible.

  An empty query sends no request, because servers answer it with every symbol in the workspace. Requests run in the picker fetch worker, never in the Editor process. `MingaEditor.PickerUI` starts a new fetch for every query edit; the effect scheduler stops the superseded worker, and `Minga.LSP.Client` sends `$/cancelRequest` when the requesting worker exits. Each fetch is tagged with its query (`fetch_identity/1`), so a late result for an older query is discarded.

  Opened via `SPC s w` or the `:workspace_symbols` command.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.Buffer
  alias Minga.Core.PositionEncoding
  alias MingaEditor.State, as: EditorState
  alias Minga.LSP.Client
  alias Minga.LSP.SyncServer
  alias MingaEditor.UI.Picker
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.LocationSource
  alias MingaEditor.UI.Picker.Source

  @request_timeout 5_000

  @impl true
  @spec title() :: String.t()
  def title, do: "Workspace Symbols"

  @impl true
  @spec opens_in_window?() :: boolean()
  def opens_in_window?, do: true

  @impl true
  @spec row_layout() :: MingaEditor.UI.Picker.Source.row_layout()
  def row_layout, do: :aligned_rail

  @impl true
  @spec label_style() :: MingaEditor.UI.Picker.Source.label_style()
  def label_style, do: :monospaced

  @impl true
  @spec placeholder() :: String.t()
  def placeholder, do: "Filter workspace symbols…"

  @impl true
  @spec confirm_word() :: String.t()
  def confirm_word, do: "jump"

  @impl true
  @spec preview?() :: boolean()
  def preview?, do: true

  @impl true
  @spec async?() :: boolean()
  def async?, do: true

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{buffers: %{active: buf}} = context) when is_pid(buf) do
    case fetch_identity(context) do
      "" -> []
      query -> request_symbols(buf, query)
    end
  end

  def candidates(_state), do: []

  @doc "Returns the query a fetch asks the server for; it tags the fetch so results for older queries are stale."
  @spec fetch_identity(Context.t()) :: String.t()
  def fetch_identity(%Context{picker_ui: %{source: __MODULE__, picker: %Picker{query: query}}}),
    do: query

  # A picker that is opening has no query yet; any other open picker's query belongs to that picker.
  def fetch_identity(%Context{}), do: ""

  @spec request_symbols(pid(), String.t()) :: [Item.t()]
  defp request_symbols(buf, query) do
    case lsp_client_for(buf) do
      nil ->
        []

      client ->
        # minga:allow-blocking — candidates/1 runs in the picker fetch worker (async?/0 is true)
        case Client.request_sync(
               client,
               "workspace/symbol",
               %{"query" => query},
               @request_timeout
             ) do
          {:ok, symbols} when is_list(symbols) ->
            encoding = client_encoding(client)
            Enum.map(symbols, &format_symbol(&1, encoding))

          _ ->
            []
        end
    end
  end

  @spec client_encoding(pid()) :: PositionEncoding.encoding()
  defp client_encoding(client) do
    case Client.Metadata.get(client) do
      %Client.Metadata{encoding: enc} -> enc
      nil -> :utf16
    end
  end

  @impl true
  @spec on_select(Item.t(), term()) :: term()
  def on_select(%Item{id: {path, line, col}, meta: %{lsp_encoding: encoding}}, state) do
    state = MingaEditor.Editing.record_jump_here(state)
    state = open_or_switch_to_file(state, path)

    with buf when is_pid(buf) <- state.workspace.buffers.active,
         %{file_path: ^path, lines: [text], version: version, change_sequence: sequence} <-
           Buffer.render_snapshot(buf, line, 1),
         {:ok, byte_col} <- PositionEncoding.exact_byte_column(text, col, encoding) do
      Buffer.move_to_if_snapshot(buf, {path, version, sequence}, {line, byte_col})
    end

    state
  end

  @impl true
  @spec actions(Item.t()) :: [Source.action_entry()]
  def actions(%Item{id: {path, _line, _col}}) when is_binary(path),
    do: LocationSource.location_actions()

  def actions(_item), do: []

  @impl true
  @spec on_action(term(), Item.t(), term()) :: term()
  def on_action(:open, item, state), do: on_select(item, state)

  def on_action(:open_split, item, state) do
    state
    |> Source.split_vertical_focused()
    |> then(&on_select(item, &1))
  end

  def on_action(:copy_location, %Item{id: {path, line, _col}}, state),
    do: LocationSource.copy_location(state, path, line + 1)

  def on_action(_action, _item, state), do: state

  @impl true
  @spec action_disposition(term(), Item.t()) :: Source.action_disposition()
  def action_disposition(action, item), do: LocationSource.action_disposition(action, item)

  # ── Private ────────────────────────────────────────────────────────────────

  @spec format_symbol(map(), PositionEncoding.encoding()) :: Item.t()
  defp format_symbol(sym, encoding) do
    location = sym["location"]
    uri = location["uri"]
    range = location["range"]
    start = range["start"]
    line = start["line"]
    col = start["character"]
    path = SyncServer.uri_to_path(uri)

    name = sym["name"]
    kind = symbol_kind_icon(sym["kind"])
    kind_label = symbol_kind_label(sym["kind"])
    container = Map.get(sym, "containerName", "")

    label = "#{kind} #{name}"
    display_path = shorten_path(path)
    line_num = line + 1

    %Item{
      id: {path, line, col},
      label: label,
      description: "#{display_path}:#{line_num}",
      annotation: kind_label,
      search_text: container,
      meta: %{lsp_encoding: encoding}
    }
  end

  @spec lsp_client_for(pid()) :: pid() | nil
  defp lsp_client_for(buffer_pid) do
    case SyncServer.clients_for_buffer(buffer_pid) do
      [client | _] -> client
      [] -> nil
    end
  end

  @spec open_or_switch_to_file(EditorState.t(), String.t()) :: EditorState.t()
  defp open_or_switch_to_file(state, file_path) do
    case MingaEditor.Handlers.BufferRegistry.open_or_activate_path(state, file_path) do
      {:ok, new_state, _pid, _status} ->
        new_state

      {:error, _} ->
        MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
          state,
          "Could not open #{file_path}"
        )
    end
  end

  @spec shorten_path(String.t()) :: String.t()
  defp shorten_path(path) do
    case Minga.Project.root() do
      nil -> path
      root -> Path.relative_to(path, root)
    end
  end

  @spec symbol_kind_icon(non_neg_integer() | nil) :: String.t()
  defp symbol_kind_icon(2), do: "󰆧"
  defp symbol_kind_icon(5), do: ""
  defp symbol_kind_icon(6), do: "󰊕"
  defp symbol_kind_icon(8), do: ""
  defp symbol_kind_icon(9), do: ""
  defp symbol_kind_icon(10), do: ""
  defp symbol_kind_icon(11), do: ""
  defp symbol_kind_icon(12), do: "󰊕"
  defp symbol_kind_icon(13), do: ""
  defp symbol_kind_icon(14), do: ""
  defp symbol_kind_icon(23), do: ""
  defp symbol_kind_icon(_), do: "󰊕"

  @spec symbol_kind_label(non_neg_integer() | nil) :: String.t()
  defp symbol_kind_label(1), do: "file"
  defp symbol_kind_label(2), do: "module"
  defp symbol_kind_label(3), do: "namespace"
  defp symbol_kind_label(5), do: "class"
  defp symbol_kind_label(6), do: "method"
  defp symbol_kind_label(8), do: "field"
  defp symbol_kind_label(9), do: "constructor"
  defp symbol_kind_label(10), do: "enum"
  defp symbol_kind_label(11), do: "interface"
  defp symbol_kind_label(12), do: "function"
  defp symbol_kind_label(13), do: "variable"
  defp symbol_kind_label(14), do: "constant"
  defp symbol_kind_label(23), do: "struct"
  defp symbol_kind_label(_), do: "symbol"
end
