defmodule Minga.Frontend.Adapter.GUI.HeaderBarEncoder do
  @moduledoc "Encodes window-scoped header bar state (`gui_header_bar`, opcode `0xC7`), suppressing duplicate frames via `Caches.last_header_bar_fp`."

  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.Wire.Writer
  alias Minga.Protocol.{Encode, Opcodes}
  alias Minga.RenderModel.UI.HeaderBar
  alias Minga.RenderModel.UI.HeaderBar.AgentItem

  @doc "Encodes `%HeaderBar{}` into a framed `0xC7` command when changed since the cached fingerprint."
  @spec encode(HeaderBar.t(), Caches.t()) :: {binary() | nil, Caches.t()}
  def encode(%HeaderBar{} = model, %Caches{} = caches) do
    fp = :erlang.phash2(model)

    if fp == caches.last_header_bar_fp do
      {nil, caches}
    else
      {encode_command(model), %{caches | last_header_bar_fp: fp}}
    end
  end

  @doc "Encodes one `%HeaderBar{}` into a framed `gui_header_bar` (`0xC7`) command binary."
  @spec encode_command(HeaderBar.t()) :: binary()
  def encode_command(%HeaderBar{} = model) do
    fields = %{
      offer: model.offer,
      hide_interactive_controls: if(model.hide_interactive_controls?, do: 1, else: 0),
      project_kind: model.project_kind,
      project_label: model.project_label,
      agent_items: Enum.map(model.agent_items, &agent_item/1),
      connected_count: model.connected_count,
      degraded_severity: model.degraded_severity,
      has_configured_hosts: if(model.has_configured_hosts?, do: 1, else: 0),
      pane_toggle_flags: model.pane_toggle_flags
    }

    payload = fields |> Encode.encode_gui_header_bar() |> :erlang.iolist_to_binary()

    :gui_header_bar
    |> Writer.new()
    |> Writer.uint8(:opcode, Opcodes.gui_header_bar())
    |> Writer.payload32(:payload, payload)
    |> Writer.finish()
  end

  @spec agent_item(AgentItem.t()) :: map()
  defp agent_item(%AgentItem{} = item) do
    %{
      item_id: item.item_id,
      state: item.state,
      label: item.label,
      compact_label: item.compact_label,
      count: item.count,
      command: item.target
    }
  end
end
