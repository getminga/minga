defmodule Minga.Frontend.Adapter.GUI.AgentTranscriptImagesEncoder do
  @moduledoc false

  alias Minga.Frontend.Adapter.GUI.{AssetEncoder, Caches}
  alias Minga.RenderModel.UI.AgentChat

  @surface_transcript 0

  @spec encode(AgentChat.t(), Caches.t()) :: {binary() | nil, Caches.t()}
  def encode(%AgentChat{visible?: visible?, message_images: message_images}, %Caches{} = caches) do
    entries = if visible?, do: to_wire_entries(message_images), else: []

    cond do
      entries == [] and caches.last_transcript_images in [nil, []] ->
        {nil, caches}

      entries == caches.last_transcript_images ->
        {nil, caches}

      true ->
        {AssetEncoder.encode_message_images(@surface_transcript, entries),
         %{caches | last_transcript_images: entries}}
    end
  end

  @spec to_wire_entries([{pos_integer(), [AgentChat.message_image()]}]) ::
          [AssetEncoder.message_image_entry()]
  def to_wire_entries(message_images) do
    for {id, [_ | _] = images} <- message_images do
      %{
        message_id: id,
        images:
          Enum.map(images, fn img ->
            %{
              start_byte: img.start_byte,
              end_byte: img.end_byte,
              label: img.label,
              filename: img.filename,
              media_type: img.media_type,
              byte_size: img.byte_size,
              sha256: if(img.available?, do: img.sha256, else: ""),
              available: if(img.available?, do: 1, else: 0)
            }
          end)
      }
    end
  end
end
