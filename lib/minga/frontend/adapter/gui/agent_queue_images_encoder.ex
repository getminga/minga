defmodule Minga.Frontend.Adapter.GUI.AgentQueueImagesEncoder do
  @moduledoc false

  alias Minga.Frontend.Adapter.GUI.{AgentTranscriptImagesEncoder, AssetEncoder, Caches}
  alias Minga.RenderModel.UI.Queue

  @surface_queue 1

  @spec encode(Queue.t(), Caches.t()) :: {binary() | nil, Caches.t()}
  def encode(%Queue{visible?: visible?, message_images: message_images}, %Caches{} = caches) do
    entries =
      if visible?, do: AgentTranscriptImagesEncoder.to_wire_entries(message_images), else: []

    cond do
      entries == [] and caches.last_queue_images in [nil, []] ->
        {nil, caches}

      entries == caches.last_queue_images ->
        {nil, caches}

      true ->
        {AssetEncoder.encode_message_images(@surface_queue, entries),
         %{caches | last_queue_images: entries}}
    end
  end
end
