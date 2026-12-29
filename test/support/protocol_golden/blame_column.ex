defmodule Minga.Test.ProtocolGolden.BlameColumn do
  @moduledoc """
  Wire examples for the resident blame column in `docs/GUI_PROTOCOL.md`.

  These are documented inbound fixtures: they describe the complete gutter
  command without calling a production blame encoder. The snapshot deliberately
  splits one logical splice across two sections. Its expected value contains one
  ordered list of parts, as specified for repeatable gutter sections.
  """

  alias Minga.Test.ProtocolGolden
  alias Minga.Test.ProtocolGolden.Messages
  alias Minga.Test.ProtocolGolden.Schema
  alias Minga.Test.ProtocolGolden.Wire

  @opcode "gui_gutter"
  @width 12
  @epoch 19
  @sequence 0x2_0000_002A
  @offer 0x3_0000_0009

  @spec fixtures() :: [Messages.fixture()]
  def fixtures do
    first = [group(21, 2, 1, 3, "Zoë · 2d"), group(22, 1, 2, 0, "You · now")]

    last = [
      group(23, 1, 3, 3, "Minga · 4h"),
      group(24, 1, 0, 0, "Unavailable"),
      group(25, 1, 4, 1, "Blame is stale"),
      group(26, 1, 5, 1, "Mixed authorship")
    ]

    [
      gutter("blame_snapshot", header(0, 0, 1, @offer, @sequence, 7, 2), [
        [part(0, 0, 0, first)],
        [part(0, 0, 1, last)]
      ]),
      gutter("blame_retain", header(1, 1, 1, @offer, @sequence, 7, 0), []),
      gutter("blame_splice", header(2, 1, 2, @offer + 1, @sequence + 1, 8, 2), [splice_parts()]),
      gutter("blame_source_advance", header(2, 2, 3, @offer + 2, @sequence + 2, 8, 0), []),
      gutter("blame_clear", nil, [])
    ]
  end

  @spec unit_fixtures() :: [ProtocolGolden.fixture()]
  def unit_fixtures do
    [
      unit(
        "blame_column",
        "GuiGutterBlameColumn",
        header(2, 1, 2, @offer + 1, @sequence + 1, 8, 2)
      ),
      unit("blame_chunks", "GuiGutterBlameChunks", splice_parts())
    ]
  end

  # The second splice is expressed at line 3 in the immutable base, even
  # though the insertion at line 0 moves the Minga group to line 4.
  defp splice_parts do
    [
      part(0, 0, 0, [group(35, 1, 2, 0, "You · now")]),
      part(3, 1, 0, [group(23, 1, 3, 3, "Minga · 5h")])
    ]
  end

  defp header(mode, base, revision, offer, sequence, lines, parts) do
    %{
      mode: mode,
      content_epoch: @epoch,
      buffer_sequence: sequence,
      source_line_count: lines,
      width_cells: @width,
      base_revision: base,
      revision: revision,
      offer: offer,
      part_count: parts
    }
  end

  defp part(start, delete_count, index, groups),
    do: %{start_line: start, delete_line_count: delete_count, part: index, groups: groups}

  defp group(id, lines, role, flags, label),
    do: %{group_id: id, line_count: lines, role: role, flags: flags, label: label}

  defp gutter(name, header, chunks) do
    window =
      section("window", %{
        window_id: 3,
        content_row: 2,
        content_col: 0,
        content_height: 24,
        is_active: 1,
        content_width: 6 + if(header, do: @width, else: 0)
      })

    config =
      section("config", %{
        cursor_line: 4,
        line_number_style: 1,
        line_number_width: 4,
        sign_col_width: 2
      })

    entries = section("entries", [])
    column = if header, do: [{"blame_column", section("blame_column", header)}], else: []

    parts =
      case chunks do
        [] -> []
        _ -> [{"blame_chunks", Wire.concat(Enum.map(chunks, &section("blame_chunks", &1)))}]
      end

    count = 3 + length(column) + length(chunks)
    fields = [{nil, Wire.u8(count)}, {"window", window}, {"config", config}, {"entries", entries}]
    Messages.documented_inbound(@opcode, name, Wire.record(fields ++ column ++ parts))
  end

  defp section(name, value) do
    {id, _name, payload} = Schema.section_entry(@opcode, name, value)
    Wire.section(id, 16, payload)
  end

  defp unit(name, decoder, value) do
    %{
      name: "gui_gutter.#{name}",
      decoder: decoder,
      payload: @opcode |> Schema.section(name, value) |> Wire.bytes(),
      expected: value
    }
  end
end
