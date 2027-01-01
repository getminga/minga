defmodule Minga.Protocol.GoldenMessagesTest do
  @moduledoc """
  Guards the whole-message golden fixtures in `test/fixtures/protocol_golden/beam_to_frontend.json` and `frontend_to_beam.json` (#5429).

  Building the fixtures already proves each one: an inbound fixture's description must serialize to the exact bytes the BEAM's encoder wrote, and an outbound fixture's bytes must decode to the term it states. This suite keeps the committed files current and every message in both directions and every `gui_action` kind covered. The Rust test `every_hand_written_opcode_has_a_fixture` also checks the inbound side against the crate's list of hand-written opcodes.
  """

  use ExUnit.Case, async: true

  alias Minga.Test.ProtocolGolden.Messages
  alias Minga.Test.ProtocolGolden.OverlayCollection
  alias Minga.Test.ProtocolGolden.Schema

  @fixtures_dir Path.expand("../../fixtures/protocol_golden", __DIR__)

  setup_all do
    %{inbound: Messages.beam_to_frontend(), outbound: Messages.frontend_to_beam()}
  end

  test "the committed fixture files match the fixtures", %{outbound: outbound} do
    for {file, contents} <- [
          {"beam_to_frontend.json", Messages.json(Messages.beam_to_frontend_file())},
          {"frontend_to_beam.json", Messages.json(outbound)},
          {"overlay_collection_commands.json", Messages.json(OverlayCollection.commands())},
          {"overlay_collection_packets.json", JSON.encode!(OverlayCollection.packets()) <> "\n"}
        ] do
      assert File.read!(Path.join(@fixtures_dir, file)) == contents,
             "#{file} is stale. Run `MIX_ENV=test mix protocol.golden` to regenerate it."
    end
  end

  test "every frontend_to_beam opcode and gui_action kind has a fixture", %{outbound: outbound} do
    messages = MapSet.new(outbound, & &1.message)
    actions = MapSet.new(outbound, & &1.action)

    for %{"name" => name, "direction" => "frontend_to_beam"} <- Schema.opcodes() do
      assert MapSet.member?(messages, name), "no fixture for #{name}"
    end

    for {action, _value} <- Schema.gui_actions() do
      assert MapSet.member?(actions, action), "no fixture for gui_action #{action}"
    end
  end

  test "every beam_to_frontend opcode has a fixture", %{inbound: inbound} do
    messages = MapSet.new(inbound, & &1.message)

    for %{"name" => name, "direction" => "beam_to_frontend"} <- Schema.opcodes() do
      assert MapSet.member?(messages, name), "no fixture for #{name}"
    end
  end

  test "fixture names are unique and name their message", %{inbound: inbound, outbound: outbound} do
    fixtures = inbound ++ outbound
    names = Enum.map(fixtures, & &1.name)
    assert names == Enum.uniq(names)

    for fixture <- fixtures do
      prefix = if fixture.action, do: "gui_action.#{fixture.action}.", else: "#{fixture.message}."

      assert String.starts_with?(fixture.name, prefix),
             "#{fixture.name} does not start with #{prefix}"

      assert <<opcode, _rest::binary>> = fixture.payload
      assert opcode == fixture.opcode
    end
  end
end
