defmodule Minga.Parser.ProtocolStructuralNavTest do
  use ExUnit.Case, async: true

  alias Minga.Parser.Protocol
  alias Minga.Parser.StructuralNavResult

  @op_request_structural_nav 0x2F
  @op_node_info 0x3D

  test "rejects reversed and non-enclosing ranges but permits equal extents" do
    id = 42
    inner = <<1::32, 2::32, 1::32, 4::32>>
    reversed = <<1::32, 4::32, 1::32, 2::32>>
    non_enclosing = <<1::32, 3::32, 1::32, 5::32>>

    assert {:error, {:malformed_ancestor_chain, ^id}} =
             Protocol.decode_event(<<0x48, id::32, 1::32, reversed::binary>>)

    assert {:error, {:malformed_ancestor_chain, ^id}} =
             Protocol.decode_event(<<0x48, id::32, 2::32, inner::binary, non_enclosing::binary>>)

    assert {:ok, {:ancestor_chain_result, ^id, [{1, 2, 1, 4}, {1, 2, 1, 4}]}} =
             Protocol.decode_event(<<0x48, id::32, 2::32, inner::binary, inner::binary>>)
  end

  describe "request_structural_nav" do
    test "encodes buffer id, request id, row, column, and action" do
      assert <<@op_request_structural_nav, 7::32, 42::32, 3::32, 11::32, 2>> =
               Protocol.encode_request_structural_nav(7, 42, 3, 11, 2)
    end

    test "rejects invalid and retired ancestor-depth actions" do
      for action <- [4, 16, 18, 255] do
        assert_raise FunctionClauseError, fn ->
          Protocol.encode_request_structural_nav(7, 42, 3, 11, action)
        end
      end
    end

    test "decodes a found node_info response" do
      payload =
        <<@op_node_info, 42::32, 1, 1::32, 2::32, 3::32, 4::32, 15::16, "call_expression">>

      assert {:ok, {:node_info, 42, result}} = Protocol.decode_event(payload)
      assert %StructuralNavResult{} = result
      assert result.start_row == 1
      assert result.start_col == 2
      assert result.end_row == 3
      assert result.end_col == 4
      assert result.type_name == "call_expression"
    end

    test "decodes an empty node_info response" do
      payload = <<@op_node_info, 42::32, 0>>
      assert {:ok, {:node_info, 42, nil}} = Protocol.decode_event(payload)
    end
  end
end
