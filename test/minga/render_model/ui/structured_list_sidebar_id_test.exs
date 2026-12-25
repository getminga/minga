defmodule Minga.RenderModel.UI.StructuredListSidebarIDTest do
  use ExUnit.Case, async: true

  alias Minga.RenderModel.UI.StructuredList

  test "extension_sidebar_instance_id/1 is deterministic and non-zero" do
    id_a = StructuredList.extension_sidebar_instance_id("sessions")
    id_b = StructuredList.extension_sidebar_instance_id("observatory")
    assert is_integer(id_a) and id_a > 0
    assert id_a == StructuredList.extension_sidebar_instance_id("sessions")
    assert id_a != id_b
  end

  test "row and control flag helpers match protocol_schema.toml bit positions" do
    assert StructuredList.control_active() == 0x01
    assert StructuredList.control_disabled() == 0x02
    assert StructuredList.row_tinted() == 0x04
    assert StructuredList.row_edge_mark() == 0x08
    assert StructuredList.row_actionable() == 0x10
    assert StructuredList.row_expandable() == 0x20
    assert StructuredList.row_expanded() == 0x40
    assert StructuredList.row_section_header() == 0x80
  end
end
