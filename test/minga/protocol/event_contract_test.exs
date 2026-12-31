defmodule Minga.Protocol.EventContractTest do
  @moduledoc """
  Match the tags and tuple arities returned by the two native Port decoders to the public unions their callers dispatch on. The golden suites check the fields and the schema's opcode coverage.
  """
  use ExUnit.Case, async: true

  alias Minga.Parser.Protocol, as: Parser
  alias Minga.Test.ProtocolGolden.Messages
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Frontend.Protocol.GUI
  alias MingaEditor.Target

  test "every parser reply and the frontend-compatible subset have exact event contracts" do
    replies = parser_replies()
    assert shapes(replies) == variants(Parser, :event)

    shared =
      for {payload, event} <- replies,
          {:ok, decoded} <- [Protocol.decode_event(payload)] do
        assert event == decoded
        {payload, event}
      end

    assert shapes(shared) == variants(Parser, :shared_event)
  end

  test "every decoded frontend event and GUI action has a public match arm" do
    events =
      for fixture <- Messages.frontend_to_beam(), Map.get(fixture, :beam_decoded, true) do
        assert {:ok, event} = Protocol.decode_event(fixture.payload)
        {fixture.payload, event}
      end

    # The golden prompt uses cell widths. A proportional font adds one field carrying the 95 printable ASCII advances.
    advances = :binary.copy(<<70::16>>, 95)

    measured =
      <<0x07, 0x66, 65_534::16, 123::64, 12::16, 3::16, 1, 500::16, 85::16, 135::16,
        advances::binary>>

    assert {:ok, {:gui_action, prompt}} = Protocol.decode_event(measured)

    # Focus observations reuse the surface_action opcode but decode to a separate event.
    focus_payload = <<0x07, 0x89, 199, 123::64, 5, "enter", 0::64>>
    assert {:ok, {:gui_action, focus}} = Protocol.decode_event(focus_payload)
    assert focus == {:extension_focus, :card, :enter, 123}

    actions = for {_, {:gui_action, action}} <- events, do: action
    assert MapSet.new([prompt, focus | actions], &shape/1) == variants(GUI, :gui_action)

    expected = MapSet.union(shapes(events), variants(Parser, :shared_event))
    assert expected == variants(Protocol, :input_event)
  end

  defp parser_replies do
    ancestors = fixtures("parser_ancestor_chain.json")["ancestor_chain_result"]

    for entry <-
          fixtures("parser_to_beam.json") ++
            fixtures("parser_indent_unavailable.json") ++ ancestors,
        entry["expected"]["invalid"] != true do
      payload = Base.decode64!(entry["payload"])
      assert {:ok, event} = Parser.decode_event(payload)
      {payload, event}
    end
  end

  defp fixtures(file) do
    Path.expand("../../fixtures/protocol_golden/#{file}", __DIR__)
    |> File.read!()
    |> JSON.decode!()
  end

  defp shapes(replies), do: MapSet.new(replies, fn {_, event} -> shape(event) end)
  defp shape(%Target{}), do: Target
  defp shape(event) when is_atom(event), do: event
  defp shape(event) when is_tuple(event), do: {elem(event, 0), tuple_size(event)}

  defp variants(module, name) do
    {:ok, types} = Code.Typespec.fetch_types(module)

    {^name, {:type, _, :union, arms}, []} =
      List.keyfind(Keyword.get_values(types, :type), name, 0)

    arms |> Enum.flat_map(&arm/1) |> MapSet.new()
  end

  defp arm({:type, _, :tuple, [{:atom, _, tag} | fields]}), do: [{tag, length(fields) + 1}]
  defp arm({:atom, _, tag}), do: [tag]

  defp arm({:user_type, _, :shared_event, []}),
    do: MapSet.to_list(variants(Parser, :shared_event))

  defp arm({:remote_type, _, [{:atom, _, Parser}, {:atom, _, :shared_event}, []]}),
    do: MapSet.to_list(variants(Parser, :shared_event))

  defp arm({:remote_type, _, [{:atom, _, Target}, {:atom, _, :t}, []]}), do: [Target]
end
