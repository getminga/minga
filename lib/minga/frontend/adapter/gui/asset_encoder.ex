defmodule Minga.Frontend.Adapter.GUI.AssetEncoder do
  @moduledoc """
  Binary protocol encoder for the content-addressed asset channel (#5298):

  - `asset_put` (`0xBF`, `len32`): transfers one chunk (at most 256 KiB) of an asset identified by `sha256`.
  - `asset_release` (`0xC0`, `len16`): releases an asset from the frontend cache when no live row references it.
  - `gui_inline_object_assets` (`0xC1`, `len16`): binds inline objects in a window to their `sha256` and display metadata.
  """

  alias Minga.Frontend.Adapter.GUI.Wire.Writer
  alias Minga.Protocol.{Encode, Opcodes}

  @op_asset_put Opcodes.asset_put()
  @op_asset_release Opcodes.asset_release()
  @op_gui_inline_object_assets Opcodes.gui_inline_object_assets()
  @op_gui_inline_object_preview Opcodes.gui_inline_object_preview()
  @op_gui_message_images Opcodes.gui_message_images()

  @typedoc "Binding from an inline object id to its content-addressed asset metadata."
  @type object_asset :: %{
          required(:object_id) => non_neg_integer(),
          required(:sha256) => String.t(),
          required(:media_type) => String.t(),
          required(:byte_size) => non_neg_integer(),
          required(:filename) => String.t()
        }

  @typedoc "One image attachment rendered inside a sent transcript message or queued row."
  @type message_image :: %{
          required(:start_byte) => non_neg_integer(),
          required(:end_byte) => non_neg_integer(),
          required(:label) => String.t(),
          required(:filename) => String.t(),
          required(:media_type) => String.t(),
          required(:byte_size) => non_neg_integer(),
          required(:sha256) => String.t(),
          required(:available) => 0 | 1
        }

  @typedoc "All image attachments belonging to one transcript message or queue row."
  @type message_image_entry :: %{
          required(:message_id) => non_neg_integer(),
          required(:images) => [message_image()]
        }

  @doc "Encodes one `asset_put` chunk command."
  @spec encode_asset_put(String.t(), non_neg_integer(), non_neg_integer(), String.t(), binary()) ::
          binary()
  def encode_asset_put(sha256, total_bytes, offset, media_type, data)
      when is_binary(sha256) and is_integer(total_bytes) and total_bytes >= 0 and
             is_integer(offset) and offset >= 0 and is_binary(media_type) and is_binary(data) do
    payload =
      %{
        sha256: sha256,
        total_bytes: total_bytes,
        offset: offset,
        media_type: media_type,
        data: data
      }
      |> Encode.encode_asset_put()
      |> IO.iodata_to_binary()

    :asset_put
    |> Writer.new()
    |> Writer.uint8(:opcode, @op_asset_put)
    |> Writer.payload32(:payload, payload)
    |> Writer.finish()
  end

  @doc "Encodes an `asset_release` command."
  @spec encode_asset_release(String.t()) :: binary()
  def encode_asset_release(sha256) when is_binary(sha256) do
    payload =
      %{sha256: sha256}
      |> Encode.encode_asset_release()
      |> IO.iodata_to_binary()

    :asset_release
    |> Writer.new()
    |> Writer.uint8(:opcode, @op_asset_release)
    |> Writer.payload16(:payload, payload)
    |> Writer.finish()
  end

  @doc "Encodes a `gui_inline_object_assets` binding command for one window."
  @spec encode_inline_object_assets(non_neg_integer(), [object_asset()]) :: binary()
  def encode_inline_object_assets(window_id, entries)
      when is_integer(window_id) and window_id >= 0 and is_list(entries) do
    payload =
      %{
        window_id: window_id,
        entries: entries
      }
      |> Encode.encode_gui_inline_object_assets()
      |> IO.iodata_to_binary()

    :gui_inline_object_assets
    |> Writer.new()
    |> Writer.uint8(:opcode, @op_gui_inline_object_assets)
    |> Writer.payload16(:payload, payload)
    |> Writer.finish()
  end

  @doc "Encodes a `gui_inline_object_preview` command (`object_id == 0` dismisses, `> 0` opens with focus)."
  @spec encode_inline_object_preview(non_neg_integer(), non_neg_integer()) :: binary()
  def encode_inline_object_preview(window_id, object_id)
      when is_integer(window_id) and window_id >= 0 and is_integer(object_id) and object_id >= 0 do
    payload =
      %{
        window_id: window_id,
        object_id: object_id
      }
      |> Encode.encode_gui_inline_object_preview()
      |> IO.iodata_to_binary()

    :gui_inline_object_preview
    |> Writer.new()
    |> Writer.uint8(:opcode, @op_gui_inline_object_preview)
    |> Writer.payload16(:payload, payload)
    |> Writer.finish()
  end

  @doc "Encodes a `gui_message_images` replace-per-surface snapshot (`surface`: `0` transcript, `1` queue)."
  @spec encode_message_images(0 | 1, [message_image_entry()]) :: binary()
  def encode_message_images(surface, entries)
      when surface in [0, 1] and is_list(entries) do
    payload =
      %{
        surface: surface,
        entries: entries
      }
      |> Encode.encode_gui_message_images()
      |> IO.iodata_to_binary()

    :gui_message_images
    |> Writer.new()
    |> Writer.uint8(:opcode, @op_gui_message_images)
    |> Writer.payload32(:payload, payload)
    |> Writer.finish()
  end
end
