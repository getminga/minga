defmodule MingaEditor.UI.Picker.SymbolSource do
  @moduledoc """
  Picker source for tree-sitter document symbols in the active buffer.

  `open/1` asks the parser for the active buffer's symbols, which come from its `tags.scm` query, and opens the picker with them in the source context. For a buffer without tag support, or without a parser, no picker opens.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.Buffer
  alias Minga.Language.Symbol
  alias MingaEditor.Input.Ordered
  alias MingaEditor.Input.ParserQuery
  alias MingaEditor.Input.Target
  alias MingaEditor.PickerUI
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item

  @doc "Opens the document-symbol picker before allowing dependent input to run."
  @spec open(EditorState.t()) :: EditorState.t()
  def open(%{workspace: %{buffers: %{active: buffer}}} = state) when is_pid(buffer) do
    origin = ParserQuery.origin(state, buffer)

    ParserQuery.ask(state, origin, :document_symbols, fn
      state, {:ok, [_ | _] = symbols} ->
        {_, source} = origin.focus
        context = %{document_symbols: symbols, symbol_origin: {source, origin.marker}}
        {:resume, PickerUI.open(state, __MODULE__, context)}

      state, _no_picker ->
        {:abort, Ordered.picker_failed(state)}
    end)
  end

  def open(state), do: Ordered.picker_failed(state)

  @impl true
  @spec title() :: String.t()
  def title, do: "Document symbols"

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{
        picker_ui: %{context: %{document_symbols: symbols, symbol_origin: origin}}
      }),
      do: Enum.map(symbols, &format_candidate(&1, origin))

  def candidates(%Context{}), do: []

  @impl true
  @spec on_select(Item.t(), EditorState.t()) :: EditorState.t()
  def on_select(
        %Item{id: {{source, marker}, position}},
        %{workspace: %{buffers: %{active: buffer}}} = state
      )
      when is_pid(buffer) do
    with ^source <- Target.focus(state),
         :ok <- Buffer.move_to_at_marker(buffer, marker, position) do
      MingaEditor.WindowFocus.remember_active_cursor(state)
    else
      _stale -> state
    end
  end

  def on_select(_item, state), do: state

  @spec format_candidate(Symbol.t(), {Target.focus(), Buffer.Process.overwrite_marker()}) ::
          Item.t()
  defp format_candidate(
         %Symbol{kind: kind, name: name, range: {row, col, _end_row, _end_col}},
         origin
       ) do
    %Item{
      id: {origin, {row, col}},
      label: "#{kind_icon(kind)} #{name}",
      description: "line #{row + 1}",
      annotation: kind_label(kind)
    }
  end

  @spec kind_icon(Symbol.kind()) :: String.t()
  defp kind_icon(:function), do: "ƒ"
  defp kind_icon(:module), do: "M"
  defp kind_icon(:method), do: "m"
  defp kind_icon(:interface), do: "I"
  defp kind_icon(:test), do: "✓"

  @spec kind_label(Symbol.kind()) :: String.t()
  defp kind_label(:function), do: "function"
  defp kind_label(:module), do: "module"
  defp kind_label(:method), do: "method"
  defp kind_label(:interface), do: "interface"
  defp kind_label(:test), do: "test"
end
