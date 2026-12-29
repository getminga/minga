# Run explicitly with MIX_ENV=test mix run --no-start scripts/protocol_roundtrip_fuzz.exs.
# A normal mix test does not require Cargo. The golden CI gate runs this separately.
ExUnit.start()

defmodule Minga.Protocol.RoundtripFuzz do
  # Spawns Cargo, so this must not race other BEAM OS process spawns.
  use ExUnit.Case, async: false

  import Minga.Test.ProtocolGolden.Wire

  alias Minga.Frontend.Adapter.GUI.{
    Caches,
    NewProjectModalEncoder,
    OnboardingEncoder,
    PopoverCardEncoder,
    StructuredListEncoder
  }

  alias Minga.RenderModel.UI.{NewProjectModal, Onboarding, PopoverCard, StructuredList}
  alias Minga.Test.ProtocolGolden.Messages
  alias Minga.Test.ProtocolGolden.Schema
  alias Minga.Test.TempDir
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Frontend.Protocol.GUI

  @moduletag timeout: 120_000
  @root Path.expand("..", __DIR__)
  @max16 0xFFFF
  @max32 0xFFFF_FFFF
  @max64 0xFFFF_FFFF_FFFF_FFFF

  test "BEAM and minga-wire agree on whole commands and packet boundaries" do
    seed = System.get_env("MINGA_WIRE_FUZZ_SEED", "1426291") |> String.to_integer()
    :rand.seed(:exsss, {seed, 971, 2099})
    IO.puts("Protocol round-trip seed: #{seed}")

    samples = samples()
    inbound = adapter_seeds(Messages.beam_to_frontend()) ++ generated_inbound(samples)
    outbound = Messages.frontend_to_beam() ++ generated_outbound(samples)
    report_coverage(inbound, outbound)

    dir = TempDir.create!()
    write_inbound_stream(dir, inbound)
    File.write!(Path.join(dir, "outbound.json"), Messages.json(outbound))

    {output, status} =
      System.cmd(
        "cargo",
        ~w(test --locked -p minga-wire --lib roundtrip_tests::beam_roundtrip -- --exact --ignored --nocapture),
        cd: Path.join(@root, "rust"),
        env: [{"MINGA_WIRE_FUZZ_DIR", dir}],
        stderr_to_stdout: true
      )

    assert status == 0, output
    IO.write(output)

    stream = File.read!(Path.join(dir, "from_rust.packet4"))
    omitted = File.read!(Path.join(dir, "without_rust_encoder.index32"))
    assert_returned_events(outbound, stream, omitted, 0)
    IO.puts("#{length(outbound) - div(byte_size(omitted), 4)} packets checked from Rust encoders")
    assert_retired_actions()
  end

  defp adapter_seeds(fixtures) do
    # These golden suites were authored from the docs. Source their hidden
    # messages from today's production adapters, retaining the independent oracle.
    {hidden_list, _cache} =
      StructuredListEncoder.encode(StructuredList.hidden(:diagnostics), %Caches{})

    payloads = %{
      "gui_structured_list.hidden" => hidden_list,
      "gui_popover_card.hidden" => PopoverCardEncoder.encode_command(PopoverCard.hidden(:hover)),
      "gui_new_project_modal.hidden" =>
        NewProjectModalEncoder.encode_command(NewProjectModal.hidden()),
      "gui_onboarding.hidden" => OnboardingEncoder.encode_command(Onboarding.hidden())
    }

    {fixtures, unused} =
      Enum.map_reduce(fixtures, payloads, fn fixture, pending ->
        case Map.pop(pending, fixture.name) do
          {nil, pending} ->
            {fixture, pending}

          {encoded, pending} ->
            assert encoded == fixture.payload, fixture.name
            {%{fixture | payload: encoded, source: "beam_encoder"}, pending}
        end
      end)

    assert unused == %{}, "adapter seeds missing golden oracles"
    fixtures
  end

  defp samples do
    # Keep the same byte/count boundaries in every run and vary the intermediate
    # values, codepoints and packet layout with the seed.
    texts = [
      "",
      String.duplicate("x", 255),
      String.duplicate("é", 128),
      String.duplicate("p", @max16)
    ]

    generated =
      for _ <- 1..24 do
        1..:rand.uniform(48)
        |> Enum.map_join(fn _ -> Enum.random(["a", "é", "λ", "日", "🚀", "e\u0301", "\0"]) end)
      end

    (texts ++ generated)
    |> Enum.with_index()
    |> Enum.map(fn {text, index} ->
      seq = Enum.at([1, 255, 256, @max32], index) || :rand.uniform(@max32)
      offer = if index == 3, do: @max64, else: 0x1_0000_0000 + seq
      {"fuzz_#{index}", text, seq, offer}
    end)
  end

  defp generated_inbound(samples) do
    varied =
      Enum.flat_map(samples, fn {name, text, seq, _offer} ->
        [
          Messages.inbound(
            "set_title",
            name,
            Protocol.encode_set_title(text),
            record(title: rest_str(text))
          ),
          Messages.inbound(
            "reset_probe",
            name,
            Protocol.encode_reset_probe(seq),
            record(epoch: u32(seq))
          ),
          # The BEAM no longer sends this declared opcode; the cursor row is
          # part of window content. Cover its still-supported decoder from the schema.
          Messages.documented_inbound(
            "gui_cursorline",
            name,
            Schema.command_fields("gui_cursorline", %{
              col: rem(seq, 65_536),
              bg: rem(seq, 16_777_216)
            })
          )
        ]
      end)

    [
      clipboard_case("crosses_u16", String.duplicate("é", 32_768)),
      clipboard_case("wire_keeps_invalid_utf8", <<0xFF, 0xC0, 0x80>>)
      | varied
    ]
  end

  defp clipboard_case(name, text) do
    Messages.inbound(
      "clipboard_write",
      name,
      GUI.encode_clipboard_write(text, :find),
      record(target: u8(1), text: str32(text))
    )
  end

  defp generated_outbound(samples) do
    Enum.flat_map(samples, fn {name, text, seq, offer} ->
      codepoint = Enum.random([?a, ?λ, ?日, ?🚀])
      mods = :rand.uniform(16) - 1
      window = rem(seq, @max16) + 1
      delta = Enum.random([-32_768, -256, -1, 1, 256, 32_767])

      [
        event(
          "key_press",
          name,
          record(
            codepoint: u32(codepoint),
            modifiers: u8(mods),
            seq: u32(seq),
            offer: u64(offer)
          ),
          {:key_press, codepoint, mods, seq, offer}
        ),
        event(
          "horizontal_pan",
          name,
          record(window_id: u16(window), delta_columns: i16(delta), input_seq: u32(seq)),
          {:horizontal_pan, window, delta, seq}
        ),
        event("paste_event", name, record(text: str16(text)), {:paste_event, text}),
        action(
          "text_commit",
          name,
          record(origin: u8(0), text: str16(text)),
          {:text_commit, :ordered, text}
        ),
        action(
          "surface_action_payload",
          name,
          record(
            surface_id: u8(192),
            offer: u64(1),
            action_id: str8("composer_change"),
            row_id: u64(0),
            aux_id: u64(seq),
            payload: str16(text)
          ),
          {:surface_action_payload, 192, 1, "composer_change", 0, seq, text}
        )
      ]
    end)
  end

  defp event(message, name, body, value),
    do: Messages.outbound(message, name, body, &Protocol.decode_event/1, {:ok, value})

  defp action(kind, name, body, value),
    do:
      Messages.gui_action(kind, name, body, &Protocol.decode_event/1, {:ok, {:gui_action, value}})

  defp report_coverage(inbound, outbound) do
    for {direction, fixtures} <- [{"beam_to_frontend", inbound}, {"frontend_to_beam", outbound}] do
      declared =
        for %{"direction" => ^direction, "name" => name, "value" => opcode} <- Schema.opcodes(),
            into: MapSet.new(),
            do: {name, opcode}

      exercised = MapSet.new(fixtures, &{&1.message, &1.opcode})
      assert exercised == declared, "schema coverage for #{direction}"
      IO.puts("#{direction}: #{MapSet.size(exercised)} opcodes, #{length(fixtures)} messages")
    end

    actions =
      for %{action: action, payload: <<_opcode, kind, _::binary>>} <- outbound,
          is_binary(action),
          into: MapSet.new(),
          do: {action, kind}

    assert actions == MapSet.new(Schema.gui_actions())

    beam_encoders =
      inbound |> Enum.filter(&(&1.source == "beam_encoder")) |> MapSet.new(& &1.opcode)

    beam_decoders =
      outbound
      |> Enum.reject(&(Map.get(&1, :beam_decoded) == false))
      |> MapSet.new(& &1.action)
      |> MapSet.delete(nil)

    union = MapSet.new(inbound ++ outbound, & &1.opcode)

    IO.puts(
      "#{MapSet.size(union)} distinct top-level byte values, #{MapSet.size(beam_encoders)} opcodes from production BEAM encoders; #{MapSet.size(actions)} gui_action kinds (#{MapSet.size(beam_decoders)} decoded by the BEAM)"
    )
  end

  defp write_inbound_stream(dir, inbound) do
    # Exercise every message once alone, then again at a generated offset in a
    # shuffled batch. This only tests wire framing, not frame transaction admission.
    indexed = Enum.with_index(inbound)
    batches = Enum.map(indexed, &[&1]) ++ group(Enum.shuffle(indexed))

    stream =
      for batch <- batches do
        payloads = Enum.map(batch, fn {fixture, _index} -> fixture.payload end)
        [<<IO.iodata_length(payloads)::32>> | payloads]
      end

    plan = Enum.map(batches, fn batch -> Enum.map(batch, &elem(&1, 1)) end)
    File.write!(Path.join(dir, "to_rust.packet4"), stream)
    File.write!(Path.join(dir, "inbound.json"), Messages.json(inbound))
    File.write!(Path.join(dir, "batches.json"), JSON.encode!(plan))
  end

  defp group([]), do: []

  defp group(indexed) do
    {batch, rest} = Enum.split(indexed, :rand.uniform(8) + 1)
    [batch | group(rest)]
  end

  defp assert_returned_events([], stream, omitted, _index) do
    assert stream == <<>>, "extra packets from Rust"
    assert omitted == <<>>, "unused omitted fixture indexes from Rust"
  end

  defp assert_returned_events([fixture | more], stream, <<index::32, rest::binary>>, index) do
    IO.puts("#{fixture.name}: no Rust encoder; checking authored bytes")
    assert_decoded_event(fixture, fixture.payload, "authored bytes")
    assert_returned_events(more, stream, rest, index + 1)
  end

  defp assert_returned_events([fixture | more], stream, omitted, index) do
    assert <<length::32, payload::binary-size(length), rest::binary>> = stream,
           "missing or truncated packet for #{fixture.name}"

    assert payload == fixture.payload, "different Rust encoding for #{fixture.name}"
    assert_decoded_event(fixture, payload, "Rust packet")
    assert_outbound_errors(fixture, payload)
    assert_returned_events(more, rest, omitted, index + 1)
  end

  defp assert_decoded_event(fixture, payload, origin) do
    # Building the fixture compared the authored bytes with an explicit BEAM
    # term (or the documented :malformed contract). Rust bytes must match them.
    decoded = Protocol.decode_event(payload)
    label = "#{fixture.name} (#{origin})"

    if Map.get(fixture, :beam_decoded) == false do
      assert decoded == {:error, :malformed}, label
    else
      assert {:ok, _event} = decoded, label
    end
  end

  defp assert_outbound_errors(%{message: "paste_event"}, <<opcode, length::16, text::binary>>)
       when length < @max16 do
    # Unlike a malformed GUI action, a paste with a bad length falls through to unknown_opcode.
    assert Protocol.decode_event(<<opcode, length + 1::16, text::binary>>) ==
             {:error, :unknown_opcode}
  end

  defp assert_outbound_errors(
         %{action: "text_commit", name: name},
         <<opcode, kind, 0, length::16, text::binary>> = payload
       )
       when length > 0 do
    offset = :erlang.phash2(name, length)
    <<prefix::binary-size(^offset), _byte, suffix::binary>> = text
    invalid_text = <<opcode, kind, 0, length::16, prefix::binary, 0xFF, suffix::binary>>
    assert Protocol.decode_event(invalid_text) == {:error, :malformed}, name

    truncated = binary_part(payload, 0, byte_size(payload) - 1)
    assert Protocol.decode_event(truncated) == {:error, :malformed}, name
  end

  defp assert_outbound_errors(
         %{message: "frame_rejected"},
         <<legacy::binary-size(14), _disposition>>
       ) do
    assert Protocol.decode_event(legacy) == {:error, :malformed}
  end

  defp assert_outbound_errors(_fixture, _payload), do: :ok

  defp assert_retired_actions do
    opcode = Schema.opcode("gui_action")["value"]

    # Old hover action, observatory inspect, float popup dismiss and popover close.
    for {tag, body} <- [
          {0x3F, <<42::64, 0::16>>},
          {0x4D, <<12::16, "#PID<0.12.0>">>},
          {0x59, <<>>},
          {0x7E, <<42::64>>}
        ] do
      assert Protocol.decode_event(<<opcode, tag, body::binary>>) == {:error, :malformed}
    end
  end
end
