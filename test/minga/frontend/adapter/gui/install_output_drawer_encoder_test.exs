defmodule Minga.Frontend.Adapter.GUI.InstallOutputDrawerEncoderTest do
  use ExUnit.Case, async: true

  alias Minga.Frontend.Adapter.GUI.{Caches, InstallOutputDrawerEncoder}
  alias Minga.RenderModel.UI.InstallOutputDrawer
  alias Minga.Test.ProtocolGolden.Messages
  alias MingaEditor.Frontend.Protocol

  @stages [:waiting, :resolving, :downloading, :compiling, :ready, :failed]

  describe "the bytes the spec documents" do
    # Every gui_install_output_drawer fixture in docs/GUI_PROTOCOL.md (0xBA): the encoder, given the drawer the fixture
    # describes and what the frontend already holds, writes exactly the fixture's bytes.
    test "the encoder writes every gui_install_output_drawer fixture byte for byte" do
      fixtures =
        Enum.filter(Messages.beam_to_frontend(), &(&1.message == "gui_install_output_drawer"))

      assert Enum.count_until(fixtures, 15) == 15

      for fixture <- fixtures do
        {model, caches} = scene(object(fixture.expected))
        {bytes, _caches} = InstallOutputDrawerEncoder.encode(model, caches)
        assert bytes == fixture.payload, "#{fixture.name} differs from the documented bytes"
      end
    end

    test "the BEAM decodes every install_output_drawer_action fixture to the documented action" do
      fixtures =
        Enum.filter(Messages.frontend_to_beam(), &(&1.action == "install_output_drawer_action"))

      assert [_, _, _, _] = fixtures

      # documented_gui_action/5 already checked that each decoded term is the documented one; this proves the BEAM
      # decoded them rather than refusing the kind.
      for fixture <- fixtures do
        assert fixture.beam_decoded, "#{fixture.name} was refused"

        assert {:ok, {:gui_action, {:install_output_drawer_action, _offer, _action}}} =
                 Protocol.decode_event(fixture.payload)
      end
    end

    test "a close or retry with a line, a select of line 0, and an unknown kind are malformed" do
      for {kind, line} <- [{0, 3}, {1, 3}, {2, 0}, {3, 1}] do
        payload = <<0x07, 0x87, 7::64, kind, line::32>>
        assert {:error, :malformed} = Protocol.decode_event(payload)
      end
    end
  end

  describe "which lines a frame carries" do
    test "a new offer replaces the lines, then frames append only the newer ones" do
      model = running(7, 1, ["Resolving Hex dependencies...", "==> minga_org"])
      {bytes, caches} = InstallOutputDrawerEncoder.encode(model, %Caches{})
      assert %{replace: 1, first: 1, lines: [{1, _}, {2, _}]} = header(bytes)

      assert {nil, ^caches} = InstallOutputDrawerEncoder.encode(model, caches)

      grown =
        running(7, 1, ["Resolving Hex dependencies...", "==> minga_org", "Compiling 4 files"])

      {bytes, caches} = InstallOutputDrawerEncoder.encode(grown, caches)
      assert %{replace: 0, first: 1, lines: [{3, "Compiling 4 files"}]} = header(bytes)

      # A header change alone carries no lines.
      {bytes, _caches} = InstallOutputDrawerEncoder.encode(%{grown | focused?: false}, caches)
      assert %{replace: 0, lines: []} = header(bytes)
    end

    test "older lines pruned past what the frontend holds replace the lines" do
      {_bytes, caches} = InstallOutputDrawerEncoder.encode(running(7, 1, ["a", "b"]), %Caches{})

      # The frontend has 1 and 2; the drawer now keeps 5 and 6 only.
      {bytes, _caches} = InstallOutputDrawerEncoder.encode(running(7, 5, ["e", "f"]), caches)
      assert %{replace: 1, first: 5, lines: [{5, "e"}, {6, "f"}]} = header(bytes)
    end

    test "pruning that leaves the next line contiguous still appends" do
      {_bytes, caches} = InstallOutputDrawerEncoder.encode(running(7, 1, ["a", "b"]), %Caches{})

      {bytes, _caches} = InstallOutputDrawerEncoder.encode(running(7, 3, ["c"]), caches)
      assert %{replace: 0, first: 3, lines: [{3, "c"}]} = header(bytes)
    end

    test "another offer and a keyframe replace the lines" do
      {_bytes, caches} = InstallOutputDrawerEncoder.encode(running(7, 1, ["a"]), %Caches{})

      {bytes, _caches} = InstallOutputDrawerEncoder.encode(running(8, 1, ["x"]), caches)
      assert %{offer: 8, replace: 1, lines: [{1, "x"}]} = header(bytes)

      {bytes, _caches} = InstallOutputDrawerEncoder.encode(running(7, 1, ["a"]), %Caches{})
      assert %{replace: 1, lines: [{1, "a"}]} = header(bytes)
    end

    test "the hidden drawer goes out once, and in every keyframe" do
      {bytes, caches} = InstallOutputDrawerEncoder.encode(InstallOutputDrawer.hidden(), %Caches{})
      assert %{offer: 0, replace: 1, first: 0, lines: []} = header(bytes)

      assert {nil, _caches} =
               InstallOutputDrawerEncoder.encode(InstallOutputDrawer.hidden(), caches)
    end
  end

  defp running(offer, first_id, texts) do
    %InstallOutputDrawer{
      offer: offer,
      focused?: true,
      name: "minga_org",
      stage: :compiling,
      stage_label: "Compiling",
      caption: "install output",
      hints: [{:close, "q", "close"}],
      follow?: true,
      first_id: first_id,
      count: length(texts),
      lines: :queue.from_list(texts)
    }
  end

  # The fields this test reads back: offer, replace_lines, first_retained_id and the lines.
  defp header(<<0xBA, _size::32, offer::64, rest::binary>>) do
    <<_focused, name_size::16, _name::binary-size(name_size), _stage, label_size::16,
      _label::binary-size(label_size), caption_size::16, _caption::binary-size(caption_size),
      hint_count, rest::binary>> = rest

    rest = skip_hints(rest, hint_count)

    <<_follow, _selected::32, _marked::32, replace, first::32, line_count::32, rest::binary>> =
      rest

    %{offer: offer, replace: replace, first: first, lines: read_lines(rest, line_count)}
  end

  defp skip_hints(rest, 0), do: rest

  defp skip_hints(
         <<_action, key_size, _key::binary-size(key_size), label_size::16, rest::binary>>,
         n
       ) do
    <<_label::binary-size(^label_size), rest::binary>> = rest
    skip_hints(rest, n - 1)
  end

  defp read_lines(_rest, 0), do: []

  defp read_lines(<<id::32, size::16, text::binary-size(size), rest::binary>>, n),
    do: [{id, text} | read_lines(rest, n - 1)]

  # ── Fixtures to scenes ───────────────────────────────────────────────────────

  # The drawer a fixture describes, and the cache of a frontend that makes the encoder write it.
  defp scene(%{"Offer" => 0}), do: {InstallOutputDrawer.hidden(), %Caches{}}

  defp scene(fields) do
    lines = for line <- fields["Lines"], do: {line["ID"], line["Text"]}
    first_retained = fields["FirstRetainedID"]

    {texts, prior} =
      case fields["ReplaceLines"] do
        1 ->
          {Enum.map(lines, &elem(&1, 1)), nil}

        0 ->
          # The frontend holds the retained lines up to the one before the first appended line (or, for a header
          # change, three lines); their text does not travel.
          sent = sent_before(lines, first_retained)
          held = for id <- first_retained..sent//1, do: "line #{id}"
          {held ++ Enum.map(lines, &elem(&1, 1)), {:another_header, fields["Offer"], sent}}
      end

    model = %InstallOutputDrawer{
      offer: fields["Offer"],
      focused?: fields["Focused"] == 1,
      name: fields["Name"],
      stage: Enum.at(@stages, fields["Stage"]),
      stage_label: fields["StageLabel"],
      caption: fields["Caption"],
      hints: Enum.map(fields["Hints"], &{hint_action(&1["Action"]), &1["Key"], &1["Label"]}),
      follow?: fields["Follow"] == 1,
      selected: nonzero(fields["SelectedID"]),
      marked: nonzero(fields["MarkedID"]),
      first_id: first_retained,
      count: length(texts),
      lines: :queue.from_list(texts)
    }

    {model, %Caches{last_install_output_drawer: prior}}
  end

  defp sent_before([{id, _text} | _rest], _first_retained), do: id - 1
  defp sent_before([], first_retained), do: first_retained + 2

  defp hint_action(0), do: :close
  defp hint_action(1), do: :retry

  defp nonzero(0), do: nil
  defp nonzero(id), do: id

  # An expected value as plain Elixir terms.
  defp object({:object, entries}),
    do: Map.new(entries, fn {name, value} -> {name, plain(value)} end)

  defp plain({:object, _entries} = value), do: object(value)
  defp plain({:array, items}), do: Enum.map(items, &plain/1)
  defp plain({:int, value}), do: value
  defp plain({:text, value}), do: value
  defp plain({:blob, value}), do: value
end
