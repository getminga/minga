defmodule Minga.Frontend.Adapter.GUI.MenuBarEncoderTest do
  use ExUnit.Case, async: true

  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.MenuBarEncoder
  alias Minga.RenderModel.UI.ConfigState

  @op Minga.Protocol.Opcodes.gui_menu_bar()

  @item %{
    path: "f s",
    label: "Save file",
    section: "",
    kind: :command,
    command: "save",
    platform_key: "⌘S"
  }

  test "encodes each item as path, label, section, kind, command and ⌘ key in a len16 envelope" do
    {cmd, _caches} =
      MenuBarEncoder.encode(%ConfigState{options: [], leader_menu: [@item]}, Caches.new())

    item =
      <<3::16, "f s", 9::16, "Save file", 0::16, 0::8, 4::16, "save", byte_size("⌘S")::8,
        "⌘S"::binary>>

    payload = <<1::16, item::binary>>
    assert cmd == <<@op, byte_size(payload)::16, payload::binary>>
  end

  test "an unchanged menu is not re-sent, and no snapshot sends nothing" do
    state = %ConfigState{options: [], leader_menu: [@item]}
    {first, caches} = MenuBarEncoder.encode(state, Caches.new())
    assert first != nil
    assert {nil, _caches} = MenuBarEncoder.encode(state, caches)
    assert {nil, _caches} = MenuBarEncoder.encode(nil, Caches.new())
  end

  test "the whole default leader keymap fits one command and every item reads back, with the Search and Code groups" do
    items =
      MingaEditor.RenderModel.UI.LeaderMenuBuilder.build(Minga.Keymap.Defaults.leader_trie())

    assert Enum.count_until(items, 51) == 51

    {cmd, _caches} =
      MenuBarEncoder.encode(%ConfigState{options: [], leader_menu: items}, Caches.new())

    <<@op, len::16, payload::binary-size(len)>> = cmd
    <<count::16, rest::binary>> = payload
    {decoded, <<>>} = Enum.map_reduce(1..count//1, rest, fn _, bin -> decode_item(bin) end)

    assert length(decoded) == length(items)
    groups = for %{kind: 1, path: path, label: label} <- decoded, into: %{}, do: {path, label}
    assert groups["s"] == "Search"
    assert groups["c"] == "Code"
    assert %{command: "save", platform_key: "⌘S"} = Enum.find(decoded, &(&1.path == "f s"))
  end

  defp decode_item(
         <<pl::16, path::binary-size(pl), ll::16, label::binary-size(ll), sl::16,
           section::binary-size(sl), kind, cl::16, command::binary-size(cl), kl,
           key::binary-size(kl), rest::binary>>
       ) do
    {%{
       path: path,
       label: label,
       section: section,
       kind: kind,
       command: command,
       platform_key: key
     }, rest}
  end
end
