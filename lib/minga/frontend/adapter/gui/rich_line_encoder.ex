defmodule Minga.Frontend.Adapter.GUI.RichLineEncoder do
  @moduledoc """
  Encodes one styled documentation line: line type, then its styled segments. Hover and completion documentation share this layout, so frontends decode and draw both with the same code.
  """

  alias Minga.Core.Face
  alias Minga.Frontend.Adapter.GUI.Wire.Writer
  alias Minga.RenderModel.UI.HoverPopup.Line
  alias Minga.RenderModel.UI.HoverPopup.Segment

  @syntax_fallback_fg 0xBBC2CF

  @doc "Appends one line to `writer`."
  @spec encode_line(Line.t(), Writer.t()) :: Writer.t()
  def encode_line(%Line{} = line, %Writer{} = writer) do
    writer =
      writer
      |> Writer.uint8(:line_type, encode_line_type(line.line_type))
      |> Writer.uint16(:segment_count, Enum.count(line.segments))

    Enum.reduce(line.segments, writer, &encode_markdown_segment/2)
  end

  @spec encode_markdown_segment(Segment.t(), Writer.t()) :: Writer.t()
  defp encode_markdown_segment(
         %Segment{text: text, style: {:syntax, %Face{} = face}},
         %Writer{} = writer
       ) do
    writer
    |> Writer.append(<<13::8>>)
    |> Writer.rgb24(:syntax_fg, face.fg || @syntax_fallback_fg)
    |> Writer.uint8(:syntax_flags, encode_syntax_flags(face))
    |> Writer.string16(:segment_text, text)
  end

  defp encode_markdown_segment(%Segment{text: text, style: {:link, id, selected?}}, writer) do
    writer
    |> Writer.uint8(:markdown_style, if(selected?, do: 15, else: 14))
    |> Writer.uint16(:link_action_id, id)
    |> Writer.string16(:segment_text, text)
  end

  defp encode_markdown_segment(%Segment{} = segment, %Writer{} = writer) do
    writer
    |> Writer.uint8(:markdown_style, encode_markdown_style(segment.style))
    |> Writer.string16(:segment_text, segment.text)
  end

  @spec encode_syntax_flags(Face.t()) :: non_neg_integer()
  defp encode_syntax_flags(%Face{} = face) do
    bold = if face.bold, do: 0x01, else: 0
    italic = if face.italic, do: 0x02, else: 0
    underline = if face.underline, do: 0x04, else: 0
    bold + italic + underline
  end

  @spec encode_markdown_style(Segment.style()) :: non_neg_integer()
  defp encode_markdown_style(:plain), do: 0
  defp encode_markdown_style(:bold), do: 1
  defp encode_markdown_style(:italic), do: 2
  defp encode_markdown_style(:bold_italic), do: 3
  defp encode_markdown_style(:code), do: 4
  defp encode_markdown_style(:code_block), do: 5
  defp encode_markdown_style({:code_content, _lang}), do: 6
  defp encode_markdown_style(:header1), do: 7
  defp encode_markdown_style(:header2), do: 8
  defp encode_markdown_style(:header3), do: 9
  defp encode_markdown_style(:blockquote), do: 10
  defp encode_markdown_style(:list_bullet), do: 11
  defp encode_markdown_style(:rule), do: 12
  defp encode_markdown_style(_), do: 0

  @spec encode_line_type(Line.line_type()) :: non_neg_integer()
  defp encode_line_type(:text), do: 0
  defp encode_line_type(:code), do: 1
  defp encode_line_type({:code_header, _lang}), do: 2
  defp encode_line_type(:header), do: 3
  defp encode_line_type(:blockquote), do: 4
  defp encode_line_type(:list_item), do: 5
  defp encode_line_type(:rule), do: 6
  defp encode_line_type(:empty), do: 7
  defp encode_line_type(_), do: 0
end
