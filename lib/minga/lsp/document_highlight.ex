defmodule Minga.LSP.DocumentHighlight do
  @moduledoc """
  A document highlight range from the LSP server.

  Represents a single occurrence of a symbol in the current buffer,
  returned by `textDocument/documentHighlight`. Its range uses editor rows
  and half-open byte columns. The `kind` field distinguishes read from write references.
  """

  alias Minga.Buffer.{Document, Position, RenderSnapshot, TextSnapshot}
  alias Minga.Core.Unicode
  alias Minga.LSP.{PositionEncoding, TextEdit}

  @enforce_keys [
    :start_line,
    :start_col,
    :end_line,
    :end_col,
    :start_grapheme,
    :end_grapheme,
    :kind
  ]
  defstruct @enforce_keys

  @typedoc "LSP document highlight kind."
  @type kind :: :text | :read | :write

  @type t :: %__MODULE__{
          start_line: non_neg_integer(),
          start_col: non_neg_integer(),
          end_line: non_neg_integer(),
          end_col: non_neg_integer(),
          start_grapheme: non_neg_integer(),
          end_grapheme: non_neg_integer(),
          kind: kind()
        }

  @typedoc "Ranges bound to the buffer and exact snapshot that produced them."
  @type offer :: {pid(), TextSnapshot.identity(), [t()]}

  @doc "Returns highlights only for the buffer and exact snapshot this frame is painting."
  @spec for_snapshot(offer() | nil, pid(), RenderSnapshot.t()) :: [t()]
  def for_snapshot(
        {buffer, {path, version, sequence}, ranges},
        buffer,
        %RenderSnapshot{file_path: path, version: version, change_sequence: sequence}
      ),
      do: ranges

  def for_snapshot(_offer, _buffer, _snapshot), do: []

  @doc "Decodes valid highlight ranges against the document used to request them."
  @spec from_lsp([term()], Document.t(), PositionEncoding.encoding()) :: [t()]
  def from_lsp(highlights, %Document{} = doc, encoding) do
    indexed = TextEdit.index_lines(Document.content(doc))

    Enum.flat_map(highlights, &decode_highlight(&1, doc, indexed, encoding))
  end

  @spec decode_highlight(term(), Document.t(), tuple(), PositionEncoding.encoding()) :: [t()]
  defp decode_highlight(
         %{"range" => %{"start" => first, "end" => last}} = hl,
         doc,
         indexed,
         encoding
       ) do
    with {:ok, start, _} <- offset(first, indexed, encoding),
         {:ok, stop, _} when start < stop <- offset(last, indexed, encoding) do
      {start_line, start_col} = Position.from_point(doc, start)
      {end_line, end_col} = Position.from_point(doc, stop)

      kind =
        case hl["kind"] do
          2 -> :read
          3 -> :write
          _ -> :text
        end

      [
        %__MODULE__{
          start_line: start_line,
          start_col: start_col,
          end_line: end_line,
          end_col: end_col,
          start_grapheme: grapheme_column(doc, start_line, start_col, :start),
          end_grapheme: grapheme_column(doc, end_line, end_col, :end),
          kind: kind
        }
      ]
    else
      _invalid -> []
    end
  end

  defp decode_highlight(_invalid, _doc, _indexed, _encoding), do: []

  # The resident model can contain rows outside the current render snapshot. Resolve
  # its decoration columns while we still have every endpoint's producing text.
  @spec grapheme_column(Document.t(), non_neg_integer(), non_neg_integer(), :start | :end) ::
          non_neg_integer()
  defp grapheme_column(_doc, _line, 0, _side), do: 0

  defp grapheme_column(doc, line, col, side) do
    text = Document.line_at(doc, line)
    col = if side == :start, do: Unicode.clamp_to_grapheme_boundary(text, col), else: col
    Unicode.grapheme_col(text, col)
  end

  @spec offset(term(), tuple(), PositionEncoding.encoding()) ::
          {:ok, non_neg_integer(), non_neg_integer()} | :error
  defp offset(%{"line" => line, "character" => column}, indexed, encoding),
    do: TextEdit.exact_external_offset(indexed, line, column, encoding)

  defp offset(_invalid, _indexed, _encoding), do: :error
end
