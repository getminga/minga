defmodule Minga.Parser.ProtocolGoldenTest do
  @moduledoc """
  Guards the cross-language parser protocol golden fixtures in `test/fixtures/protocol_golden/`.
  """

  use ExUnit.Case, async: true

  alias Minga.Language.Highlight.InjectionRange
  alias Minga.Language.Symbol
  alias Minga.Parser.Protocol
  alias Minga.Parser.StructuralNavResult
  alias Minga.Test.ProtocolGolden.Messages
  alias Minga.Test.ProtocolGolden.Parser
  alias Minga.Test.ProtocolGolden.Schema

  @fixtures_dir Path.expand("../../fixtures/protocol_golden", __DIR__)

  # measure_text (0x27) and text_width (0x35) are tagged as parser categories in
  # docs/protocol_schema.toml for historical reasons, but belong to the frontend
  # text-measurement protocol rather than Minga.Parser.Protocol.
  @frontend_only_opcodes ["measure_text", "text_width"]

  @symbol_kind_ids %{function: 0, module: 1, method: 2, interface: 3, test: 4}

  setup_all do
    ancestors =
      @fixtures_dir
      |> Path.join("parser_ancestor_chain.json")
      |> File.read!()
      |> JSON.decode!()

    %{inbound: Parser.beam_to_parser(), outbound: Parser.parser_to_beam(), ancestors: ancestors}
  end

  test "the committed parser fixture files match the generated fixtures", %{
    inbound: inbound,
    outbound: outbound
  } do
    for {file, fixtures} <- [
          {"beam_to_parser.json", inbound},
          {"parser_to_beam.json", outbound}
        ] do
      assert File.read!(Path.join(@fixtures_dir, file)) == Messages.json(fixtures),
             "#{file} is stale. Run `MIX_ENV=test mix protocol.golden` to regenerate it."
    end
  end

  test "every beam_to_parser opcode in Minga.Parser.Protocol has a fixture", %{
    inbound: inbound,
    ancestors: %{"request_ancestor_chain" => [_ | _]}
  } do
    messages = MapSet.put(MapSet.new(inbound, & &1.message), "request_ancestor_chain")

    schema_commands =
      for %{"name" => name, "direction" => "beam_to_parser"} <- Schema.opcodes(),
          name not in @frontend_only_opcodes,
          do: name

    assert Enum.count(schema_commands) == 21

    for name <- schema_commands do
      assert MapSet.member?(messages, name), "no beam_to_parser fixture for #{name}"
    end

    refute Enum.any?(@frontend_only_opcodes, &MapSet.member?(messages, &1))
  end

  test "every parser_to_beam opcode in Minga.Parser.Protocol has a fixture", %{
    outbound: outbound,
    ancestors: %{"ancestor_chain_result" => [_ | _]}
  } do
    messages = MapSet.put(MapSet.new(outbound, & &1.message), "ancestor_chain_result")

    schema_responses =
      for %{"name" => name, "direction" => "parser_to_beam"} <- Schema.opcodes(),
          name not in @frontend_only_opcodes,
          do: name

    expected_responses = ["log_message" | schema_responses]
    assert Enum.count(expected_responses) == 18

    for name <- expected_responses do
      assert MapSet.member?(messages, name), "no parser_to_beam fixture for #{name}"
    end

    refute Enum.any?(@frontend_only_opcodes, &MapSet.member?(messages, &1))
  end

  test "fixture names are unique, start with message name, and carry matching opcode", %{
    inbound: inbound,
    outbound: outbound
  } do
    fixtures = inbound ++ outbound
    names = Enum.map(fixtures, & &1.name)
    assert names == Enum.uniq(names)

    for fixture <- fixtures do
      assert String.starts_with?(fixture.name, "#{fixture.message}."),
             "#{fixture.name} does not start with #{fixture.message}."

      assert <<opcode, _rest::binary>> = fixture.payload
      assert opcode == fixture.opcode
    end
  end

  test "every committed parser_to_beam fixture decodes through decode_event/1 to its expected fields" do
    entries =
      @fixtures_dir
      |> Path.join("parser_to_beam.json")
      |> File.read!()
      |> JSON.decode!()

    for entry <- entries do
      payload = Base.decode64!(entry["payload"])
      expected = entry["expected"]
      assert {:ok, event} = Protocol.decode_event(payload), "failed to decode #{entry["name"]}"
      assert_event_matches_expected(entry["message"], event, expected)
    end
  end

  test "an unavailable indent decodes only from an exact-length 5-byte result" do
    for %{"payload" => encoded, "expected" => %{"RequestID" => id}} <-
          @fixtures_dir
          |> Path.join("parser_indent_unavailable.json")
          |> File.read!()
          |> JSON.decode!() do
      payload = Base.decode64!(encoded)
      assert {:ok, {:indent_unavailable, ^id}} = Protocol.decode_event(payload)
      assert {:error, :malformed} = Protocol.decode_event(binary_part(payload, 0, 4))
      assert {:error, :malformed} = Protocol.decode_event(payload <> <<0>>)
    end
  end

  test "ancestor chain requests match the canonical wire vectors", %{
    ancestors: %{"request_ancestor_chain" => vectors}
  } do
    for %{
          "payload" => payload,
          "expected" => %{"buffer_id" => bid, "request_id" => rid, "row" => row, "col" => col}
        } <- vectors do
      assert Protocol.encode_request_ancestor_chain(bid, rid, row, col) == Base.decode64!(payload)
    end
  end

  test "ancestor chain replies preserve order, distinguish unavailable, and reject malformed lengths",
       %{ancestors: %{"ancestor_chain_result" => vectors}} do
    for %{"name" => name, "payload" => payload, "expected" => expected} <- vectors do
      assert Protocol.decode_event(Base.decode64!(payload)) == ancestor_event(expected), name
    end
  end

  defp ancestor_event(%{"invalid" => true, "request_id" => nil}), do: {:error, :malformed}

  defp ancestor_event(%{"invalid" => true, "request_id" => id}),
    do: {:error, {:malformed_ancestor_chain, id}}

  defp ancestor_event(%{"request_id" => id, "ranges" => nil}),
    do: {:ok, {:ancestor_chain_result, id, :unavailable}}

  defp ancestor_event(%{"request_id" => id, "ranges" => ranges}),
    do: {:ok, {:ancestor_chain_result, id, Enum.map(ranges, &List.to_tuple/1)}}

  defp assert_event_matches_expected("highlight_names", {:highlight_names, bid, names}, exp) do
    assert bid == exp["BufferID"]
    assert names == exp["Names"]
  end

  defp assert_event_matches_expected("grammar_loaded", {:grammar_loaded, success, name}, exp) do
    assert success == (exp["Success"] == 1)
    assert name == exp["Name"]
  end

  defp assert_event_matches_expected(
         "language_at_response",
         {:language_at_response, rid, name},
         exp
       ) do
    assert rid == exp["RequestID"]
    assert name == exp["Name"]
  end

  defp assert_event_matches_expected("injection_ranges", {:injection_ranges, bid, ranges}, exp) do
    assert bid == exp["BufferID"]

    assert ranges ==
             Enum.map(exp["Ranges"], fn r ->
               InjectionRange.new(r["StartByte"], r["EndByte"], r["Language"])
             end)
  end

  defp assert_event_matches_expected("fold_ranges", {:fold_ranges, bid, version, ranges}, exp) do
    assert bid == exp["BufferID"]
    assert version == exp["Version"]
    assert ranges == Enum.map(exp["Ranges"], &{&1["StartLine"], &1["EndLine"]})
  end

  defp assert_event_matches_expected("indent_result", {:indent_result, rid, line, level}, exp) do
    assert rid == exp["RequestID"]
    assert line == exp["Line"]
    assert level == exp["IndentLevel"]
  end

  defp assert_event_matches_expected("textobject_result", {:textobject_result, rid, range}, exp) do
    assert rid == exp["RequestID"]

    if exp["Found"] == 1 do
      assert range == {exp["StartRow"], exp["StartCol"], exp["EndRow"], exp["EndCol"]}
    else
      assert is_nil(range)
    end
  end

  defp assert_event_matches_expected(
         "textobject_target_result",
         {:textobject_target_result, rid, pos},
         exp
       ) do
    assert rid == exp["RequestID"]

    if exp["Found"] == 1 do
      assert pos == {exp["Row"], exp["Col"]}
    else
      assert is_nil(pos)
    end
  end

  defp assert_event_matches_expected("conceal_spans", {:conceal_spans, bid, version, spans}, exp) do
    assert bid == exp["BufferID"]
    assert version == exp["Version"]

    assert spans ==
             Enum.map(exp["Spans"], fn s ->
               %{
                 start_byte: s["StartByte"],
                 end_byte: s["EndByte"],
                 replacement: s["Replacement"]
               }
             end)
  end

  defp assert_event_matches_expected("request_reparse", {:request_reparse, bid}, exp) do
    assert bid == exp["BufferID"]
  end

  defp assert_event_matches_expected("match_item_result", {:match_item_result, rid, pos}, exp) do
    assert rid == exp["RequestID"]

    if exp["Found"] == 1 do
      assert pos == {exp["Row"], exp["Col"]}
    else
      assert is_nil(pos)
    end
  end

  defp assert_event_matches_expected("node_info", {:node_info, rid, result}, exp) do
    assert rid == exp["RequestID"]

    if exp["Found"] == 1 do
      assert result ==
               StructuralNavResult.new(
                 exp["StartRow"],
                 exp["StartCol"],
                 exp["EndRow"],
                 exp["EndCol"],
                 exp["TypeName"]
               )
    else
      assert is_nil(result)
    end
  end

  defp assert_event_matches_expected(
         "document_symbols_result",
         {:document_symbols_result, rid, symbols},
         exp
       ) do
    assert rid == exp["RequestID"]

    projected =
      Enum.map(symbols, fn %Symbol{kind: kind, name: name, range: {sr, sc, er, ec}} ->
        %{
          "Kind" => Map.fetch!(@symbol_kind_ids, kind),
          "Name" => name,
          "StartRow" => sr,
          "StartCol" => sc,
          "EndRow" => er,
          "EndCol" => ec
        }
      end)

    assert projected == exp["Symbols"]
  end

  defp assert_event_matches_expected("parse_complete", {:parse_complete, bid, version}, exp) do
    assert bid == exp["BufferID"]
    assert version == exp["Version"]
  end

  defp assert_event_matches_expected(
         "highlight_line_spans",
         {:highlight_line_spans, bid, version, lines},
         exp
       ) do
    assert bid == exp["BufferID"]
    assert version == exp["Version"]

    expected_lines =
      exp["Lines"]
      |> Enum.map(fn records ->
        for r <- records, into: <<>> do
          <<r["StartCol"]::32, r["EndCol"]::32, r["Width"]::32, r["CaptureID"]::16,
            r["PatternIndex"]::16, r["Layer"]::16, r["Flags"]::8>>
        end
      end)
      |> List.to_tuple()

    assert lines == expected_lines
  end

  defp assert_event_matches_expected(
         "budget_exceeded",
         {:budget_exceeded, subject, bid, id},
         exp
       ) do
    expected_subject = if exp["Subject"] == 0, do: :parse, else: :request
    assert subject == expected_subject
    assert bid == exp["BufferID"]
    assert id == exp["ID"]
  end

  defp assert_event_matches_expected("log_message", {:log_message, level, msg}, exp) do
    expected_level = Enum.at(["ERR", "WARN", "INFO", "DEBUG"], exp["Level"])
    assert level == expected_level
    assert msg == exp["Msg"]
  end
end
