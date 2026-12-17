defmodule Minga.Frontend.Adapter.GUI.InstallOutputDrawerEncoderTest do
  use ExUnit.Case, async: true

  alias Minga.Frontend.Adapter.GUI.{Caches, InstallOutputDrawerEncoder}
  alias Minga.Protocol.Opcodes
  alias Minga.RenderModel.UI.InstallOutputDrawer
  alias MingaEditor.Frontend.Protocol.GUI

  @running %InstallOutputDrawer{
    offer: 7,
    focused?: true,
    title: "minga_org",
    state: :working,
    state_label: "Compiling",
    footer: "install output",
    hints: [{"q", "close"}],
    lines: {"Resolving Hex dependencies...", "==> minga_org"},
    follow?: true
  }

  test "a run's lines go out once, then only the last line again and the lines after it" do
    {first, caches} = InstallOutputDrawerEncoder.encode(@running, %Caches{})
    assert %{offer: 7, replace: 1, lines: lines, follow: 1} = decode(first)
    assert lines == [{1, "Resolving Hex dependencies..."}, {2, "==> minga_org"}]

    assert {nil, ^caches} = InstallOutputDrawerEncoder.encode(@running, caches)

    grown = %{
      @running
      | lines: {"Resolving Hex dependencies...", "==> minga_org Compiling", "ok"}
    }

    {appended, caches} = InstallOutputDrawerEncoder.encode(grown, caches)
    assert %{replace: 0, lines: [{2, "==> minga_org Compiling"}, {3, "ok"}]} = decode(appended)

    {retried, _caches} =
      InstallOutputDrawerEncoder.encode(%{grown | offer: 8, lines: {"Resolving"}}, caches)

    assert %{offer: 8, replace: 1, lines: [{1, "Resolving"}]} = decode(retried)
  end

  test "a failure sends its state, the retry hint, the tinted line and the cursor" do
    {_first, caches} = InstallOutputDrawerEncoder.encode(@running, %Caches{})

    failed = %{
      @running
      | state: :failed,
        state_label: "Failed",
        hints: [{"r", "retry"}, {"q", "close"}],
        failing: 2,
        cursor: 2,
        follow?: false
    }

    {packet, _caches} = InstallOutputDrawerEncoder.encode(failed, caches)

    assert %{
             state: 5,
             state_label: "Failed",
             hints: [{"r", "retry"}, {"q", "close"}],
             failing: 2,
             cursor: 2,
             follow: 0,
             replace: 0,
             lines: [{2, "==> minga_org"}]
           } = decode(packet)
  end

  test "the hidden drawer is offer zero with no lines" do
    {packet, _caches} = InstallOutputDrawerEncoder.encode(InstallOutputDrawer.hidden(), %Caches{})
    assert %{offer: 0, title: "", hints: [], replace: 1, lines: []} = decode(packet)
  end

  test "drawer actions name the shown run, and reject a line selection without a line" do
    opcode = Opcodes.gui_action_install_output_drawer_action()

    assert GUI.decode_gui_action(opcode, <<7::64, 0, 0::32>>) ==
             {:ok, {:install_output_drawer_action, 7, :close}}

    assert GUI.decode_gui_action(opcode, <<7::64, 1, 0::32>>) ==
             {:ok, {:install_output_drawer_action, 7, :retry}}

    assert GUI.decode_gui_action(opcode, <<7::64, 2, 4::32>>) ==
             {:ok, {:install_output_drawer_action, 7, {:select, 3}}}

    assert GUI.decode_gui_action(opcode, <<7::64, 2, 0::32>>) == :error
    assert GUI.decode_gui_action(opcode, <<0::64, 0, 0::32>>) == :error
    assert GUI.decode_gui_action(opcode, <<7::64, 3, 0::32>>) == :error
  end

  defp decode(packet) do
    opcode = Opcodes.gui_install_output_drawer()
    <<^opcode, len::32, payload::binary-size(len)>> = packet

    <<offer::64, focused, tl::16, title::binary-size(tl), state, sl::16,
      state_label::binary-size(sl), fl::16, footer::binary-size(fl), hint_count, rest::binary>> =
      payload

    {hints, rest} = hints(rest, hint_count, [])

    <<failing::32, cursor::32, follow, replace, line_count::32, rest::binary>> = rest
    {lines, <<>>} = lines(rest, line_count, [])

    %{
      offer: offer,
      focused: focused,
      title: title,
      state: state,
      state_label: state_label,
      footer: footer,
      hints: hints,
      failing: failing,
      cursor: cursor,
      follow: follow,
      replace: replace,
      lines: lines
    }
  end

  defp hints(rest, 0, acc), do: {Enum.reverse(acc), rest}

  defp hints(<<kl, key::binary-size(kl), ll::16, label::binary-size(ll), rest::binary>>, n, acc),
    do: hints(rest, n - 1, [{key, label} | acc])

  defp lines(rest, 0, acc), do: {Enum.reverse(acc), rest}

  defp lines(<<id::32, tl::32, text::binary-size(tl), rest::binary>>, n, acc),
    do: lines(rest, n - 1, [{id, text} | acc])
end
