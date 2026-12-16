defmodule Minga.LSP.DocumentHighlightTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.Document
  alias Minga.LSP.DocumentHighlight

  test "decodes each highlight's kind and exact byte range, dropping invalid endpoints" do
    doc = Document.new("a\ré😀\r\ncat\n")

    highlights = [
      highlight({1, 0}, {1, 1}, 1),
      highlight({1, 1}, {1, 3}, 2),
      highlight({2, 0}, {2, 3}, 3),
      highlight({1, 2}, {1, 3}, 2),
      highlight({2, 2}, {2, 1}, 3),
      highlight({2, 0}, {2, 1}, nil),
      highlight({2, 1}, {2, 2}, 99)
    ]

    assert [
             %{start_line: 0, start_col: 2, end_line: 0, end_col: 4, kind: :text},
             %{start_line: 0, start_col: 4, end_line: 0, end_col: 8, kind: :read},
             %{start_line: 1, start_col: 0, end_line: 1, end_col: 3, kind: :write},
             %{start_line: 1, start_col: 0, end_line: 1, end_col: 1, kind: :text},
             %{start_line: 1, start_col: 1, end_line: 1, end_col: 2, kind: :text}
           ] = DocumentHighlight.from_lsp(highlights, doc, :utf16)
  end

  defp highlight({start_line, start_col}, {end_line, end_col}, kind) do
    %{
      "range" => %{
        "start" => %{"line" => start_line, "character" => start_col},
        "end" => %{"line" => end_line, "character" => end_col}
      },
      "kind" => kind
    }
  end
end
