defmodule Minga.Frontend.Adapter.GUI.WhichKeyPanelEncoder do
  @moduledoc false

  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.Wire.Writer
  alias Minga.Protocol.{Encode, Opcodes}
  alias Minga.RenderModel.UI.WhichKey

  @opcode Opcodes.gui_which_key_panel()

  @spec encode(WhichKey.t(), Caches.t()) :: {binary() | nil, Caches.t()}
  def encode(%WhichKey{} = model, %Caches{} = caches) do
    fp = :erlang.phash2(model)

    if fp != caches.last_which_key_panel_fp do
      {command(wire_fields(model)), %{caches | last_which_key_panel_fp: fp}}
    else
      {nil, caches}
    end
  end

  @spec wire_fields(WhichKey.t()) :: map()
  defp wire_fields(%WhichKey{visible: false}), do: %{visible: 0}

  defp wire_fields(%WhichKey{} = model) do
    %{
      visible: 1,
      path: model.path,
      crumbs:
        Enum.map(model.breadcrumb, fn crumb ->
          %{key: crumb.key, label: crumb.label, path: crumb.path}
        end),
      count: model.count.text,
      count_tone: tone_byte(model.count.tone),
      hints: Enum.map(model.hints, fn hint -> %{key: hint.key, label: hint.label} end),
      entries: Enum.map(model.entries, &wire_entry/1)
    }
  end

  @spec wire_entry(WhichKey.entry()) :: map()
  defp wire_entry(entry) do
    %{
      kind: kind_byte(entry.kind),
      key: entry.key,
      codepoint: entry.codepoint,
      modifiers: entry.modifiers,
      label: entry.label,
      section: entry.section,
      count: entry.count.text,
      count_tone: tone_byte(entry.count.tone),
      platform_key: entry.platform_key,
      icon: entry.icon
    }
  end

  @spec command(map()) :: binary()
  defp command(fields) do
    payload = Encode.encode_gui_which_key_panel(fields)

    :gui_which_key_panel
    |> Writer.new()
    |> Writer.uint8(:opcode, @opcode)
    |> Writer.payload32(:payload, payload)
    |> Writer.finish()
  end

  @spec tone_byte(WhichKey.tone()) :: 0 | 1 | 2
  defp tone_byte(:muted), do: 0
  defp tone_byte(:needs_you), do: 1
  defp tone_byte(:error), do: 2

  @spec kind_byte(WhichKey.kind()) :: 0 | 1
  defp kind_byte(:group), do: 1
  defp kind_byte(:command), do: 0
end
