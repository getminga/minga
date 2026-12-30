defmodule Minga.Frontend.Adapter.GUI.SubagentPeekDetailsEncoder do
  @moduledoc "Encodes `gui_subagent_peek_details` (0xC4): the selected child's assignment, model/thinking provenance, and formatted brief markdown blocks."

  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.Wire.Writer
  alias Minga.Protocol.{Encode, Opcodes}
  alias Minga.RenderModel.UI.AgentChat.MarkdownBlock
  alias Minga.RenderModel.UI.SubagentPeek

  @opcode Opcodes.gui_subagent_peek_details()
  @max_table_columns 64
  @max_table_cells 1024

  @doc "Emits `0xC4` only when the selected child's details change."
  @spec encode(SubagentPeek.t(), Caches.t()) :: {binary() | nil, Caches.t()}
  def encode(%SubagentPeek{details: nil}, %Caches{} = caches),
    do: {nil, %{caches | last_subagent_peek_details: nil}}

  def encode(%SubagentPeek{details: details}, %Caches{} = caches) do
    if details == caches.last_subagent_peek_details do
      {nil, caches}
    else
      {encode_command(details), %{caches | last_subagent_peek_details: details}}
    end
  end

  @doc "Encodes one `gui_subagent_peek_details` frame."
  @spec encode_command(SubagentPeek.details()) :: binary()
  def encode_command(%{} = details) do
    payload = details |> wire_model() |> Encode.encode_gui_subagent_peek_details()

    :gui_subagent_peek_details
    |> Writer.new()
    |> Writer.uint8(:opcode, @opcode)
    |> Writer.payload32(:payload, payload)
    |> Writer.finish()
  end

  @spec wire_model(SubagentPeek.details()) :: map()
  defp wire_model(details) do
    %{
      window_id: details.window_id,
      token: details.token,
      assignment: details.assignment,
      model: if(details.model_source == :unavailable, do: "", else: details.model),
      model_source: details.model_source,
      thinking_level:
        if(details.thinking_source in [:unavailable, :unsupported],
          do: "",
          else: details.thinking_level
        ),
      thinking_source: details.thinking_source,
      brief_blocks: Enum.map(details.brief_blocks, &encode_block/1)
    }
  end

  @spec encode_block(MarkdownBlock.t()) :: map()
  defp encode_block(%MarkdownBlock{kind: :paragraph} = block) do
    base_block(block, :paragraph)
    |> Map.put(:lines, encode_lines(block.lines))
  end

  defp encode_block(%MarkdownBlock{kind: :heading} = block) do
    base_block(block, :heading)
    |> Map.put(:level, block.level)
    |> Map.put(:lines, encode_lines(block.lines))
  end

  defp encode_block(%MarkdownBlock{kind: :list_item} = block) do
    base_block(block, :list_item)
    |> Map.put(:level, block.indent)
    |> Map.put(:flags, if(block.ordered, do: 0x01, else: 0))
    |> Map.put(:number, block.ordinal)
    |> Map.put(:lines, encode_lines(block.lines))
  end

  defp encode_block(%MarkdownBlock{kind: :blockquote} = block) do
    base_block(block, :blockquote)
    |> Map.put(:lines, encode_lines(block.lines))
  end

  defp encode_block(%MarkdownBlock{kind: :rule} = block), do: base_block(block, :rule)

  defp encode_block(%MarkdownBlock{kind: :spacer} = block) do
    base_block(block, :spacer)
    |> Map.put(:level, block.height)
  end

  defp encode_block(%MarkdownBlock{kind: :code_block} = block) do
    code =
      block.lines
      |> Enum.map_join("\n", fn runs ->
        Enum.map_join(runs, &run_text/1)
      end)

    base_block(block, :code_block)
    |> Map.put(:flags, block.flags)
    |> Map.put(:language, block.language)
    |> Map.put(:code, code)
    |> Map.put(:lines, encode_lines(block.lines))
  end

  defp encode_block(%MarkdownBlock{kind: :table} = block), do: encode_table(block)

  @spec encode_table(MarkdownBlock.t()) :: map()
  defp encode_table(%MarkdownBlock{} = block) do
    col_count = length(block.header_cells)
    row_count = length(block.rows)

    valid_table? =
      col_count >= 1 and col_count <= @max_table_columns and
        length(block.alignments) == col_count and
        Enum.all?(block.rows, &(length(&1) == col_count)) and
        row_count < @max_table_cells and
        row_count + 1 <= div(@max_table_cells, col_count)

    if valid_table? do
      header_cells =
        Enum.zip_with(block.alignments, block.header_cells, fn alignment, runs ->
          %{alignment: alignment, runs: encode_runs(runs)}
        end)

      rows =
        Enum.map(block.rows, fn row ->
          %{cells: Enum.map(row, fn cell -> %{runs: encode_runs(cell)} end)}
        end)

      base_block(block, :table)
      |> Map.put(:header_cells, header_cells)
      |> Map.put(:rows, rows)
    else
      # Degrade oversized or malformed tables to a readable paragraph so encoding never fails.
      text = table_fallback_text([block.header_cells | block.rows])

      base_block(block, :paragraph)
      |> Map.put(:lines, [%{runs: [%{text: text, fg: 0, bg: 0, flags: 0, url: ""}]}])
    end
  end

  @spec table_fallback_text([[MarkdownBlock.styled_line()]]) :: String.t()
  defp table_fallback_text(rows) do
    Enum.map_join(rows, "\n", fn row ->
      Enum.map_join(row, " | ", &line_text/1)
    end)
  end

  @spec line_text(MarkdownBlock.styled_line()) :: String.t()
  defp line_text(cell), do: Enum.map_join(cell, &run_text/1)

  @spec base_block(MarkdownBlock.t(), MarkdownBlock.kind()) :: map()
  defp base_block(block, kind) do
    %{
      block_id: block.id,
      kind: kind,
      level: 0,
      flags: 0,
      number: 0,
      language: "",
      code: "",
      runs: [],
      lines: [],
      header_cells: [],
      rows: []
    }
  end

  @spec encode_lines([MarkdownBlock.styled_line()]) :: [map()]
  defp encode_lines(lines), do: Enum.map(lines, fn runs -> %{runs: encode_runs(runs)} end)

  @spec encode_runs(MarkdownBlock.styled_line()) :: [map()]
  defp encode_runs(runs), do: Enum.map(runs, &encode_run/1)

  @spec encode_run(MarkdownBlock.styled_run()) :: map()
  defp encode_run({text, fg, bg, flags, url}) when is_binary(url) do
    %{text: text, fg: fg, bg: bg, flags: flags, url: url}
  end

  defp encode_run({text, fg, bg, flags}) do
    %{text: text, fg: fg, bg: bg, flags: flags, url: ""}
  end

  @spec run_text(MarkdownBlock.styled_run()) :: String.t()
  defp run_text({text, _fg, _bg, _flags, _url}), do: text
  defp run_text({text, _fg, _bg, _flags}), do: text
end
