defmodule Minga.Frontend.Adapter.GUI.HoverPopupEncoder do
  @moduledoc false

  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.Wire.Writer
  alias Minga.Protocol.Opcodes
  alias Minga.Frontend.Adapter.GUI.RichLineEncoder
  alias Minga.RenderModel.UI.HoverPopup

  @op_gui_hover_popup Opcodes.gui_hover_popup()
  @op_gui_hover_action Opcodes.gui_hover_action()

  @spec encode(HoverPopup.t(), Caches.t()) :: {binary() | nil, Caches.t()}
  def encode(%HoverPopup{} = model, %Caches{} = caches) do
    fp = fingerprint(model)

    if fp != caches.last_hover_popup_fp do
      {encode_command(model), %{caches | last_hover_popup_fp: fp}}
    else
      {nil, caches}
    end
  end

  @spec encode_command(HoverPopup.t()) :: binary()
  def encode_command(%HoverPopup{visible?: false}), do: <<@op_gui_hover_popup, 0::8>>

  def encode_command(%HoverPopup{} = model) do
    focused_byte = if model.focused?, do: 1, else: 0

    writer =
      :gui_hover_popup
      |> Writer.new()
      |> Writer.append(<<@op_gui_hover_popup, 1::8>>)
      |> Writer.uint16(:anchor_row, model.anchor_row)
      |> Writer.uint16(:anchor_col, model.anchor_col)
      |> Writer.uint8(:focused, focused_byte)
      |> Writer.uint16(:scroll_offset, model.scroll_offset)
      |> Writer.uint16(:line_count, Enum.count(model.content_lines))

    hover =
      model.content_lines
      |> Enum.reduce(writer, &RichLineEncoder.encode_line/2)
      |> Writer.finish()

    IO.iodata_to_binary([hover, encode_hover_action(model)])
  end

  @spec fingerprint(HoverPopup.t()) :: term()
  defp fingerprint(%HoverPopup{visible?: false}), do: :hidden

  defp fingerprint(%HoverPopup{} = model) do
    {model.visible?, model.anchor_row, model.anchor_col, model.focused?, model.scroll_offset,
     model.content_lines, model.offer_id, model.actions?, model.focus_document?, model.open_label,
     model.open_key, model.copy_document?, model.close_document?, model.document_links?}
  end

  @spec encode_hover_action(HoverPopup.t()) :: binary()
  defp encode_hover_action(%HoverPopup{
         offer_id: nil,
         actions?: false,
         focus_document?: false,
         open_label: nil
       }),
       do: <<@op_gui_hover_action, 1::16, 0::8>>

  defp encode_hover_action(%HoverPopup{} = model) do
    flags =
      if(model.actions?, do: 1, else: 0) + if(model.focus_document?, do: 2, else: 0) +
        if(model.copy_document?, do: 4, else: 0) + if(model.close_document?, do: 8, else: 0) +
        if(model.document_links?, do: 16, else: 0)

    payload =
      :gui_hover_action
      |> Writer.new()
      |> Writer.append(<<1::8>>)
      |> Writer.uint64(:offer_id, model.offer_id)
      |> Writer.uint8(:flags, flags)
      |> Writer.string16(:open_label, model.open_label || "")
      |> Writer.string16(:open_key, open_key(model))
      |> Writer.string16(:actions_key, if(model.actions?, do: model.actions_key, else: ""))
      |> Writer.finish()

    :gui_hover_action
    |> Writer.new()
    |> Writer.append(<<@op_gui_hover_action>>)
    |> Writer.payload16(:payload, payload)
    |> Writer.finish()
  end

  # A key without a label has nothing to run, so it is never sent alone.
  @spec open_key(HoverPopup.t()) :: String.t()
  defp open_key(%HoverPopup{open_label: label, open_key: key})
       when is_binary(label) and label != "" and is_binary(key),
       do: key

  defp open_key(%HoverPopup{}), do: ""
end
