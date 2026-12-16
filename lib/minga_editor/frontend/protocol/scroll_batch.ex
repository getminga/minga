defmodule MingaEditor.Frontend.Protocol.ScrollBatch do
  @moduledoc """
  Decoded `0x09` frontend-to-BEAM vertical wheel/trackpad scroll intent.

  Anchored intents (`anchored?: true`) carry a target `(anchor_line, anchor_offset)`
  in `buffer_sequence` coordinates together with client-observed
  `authoritative_scroll_seq`, `fold_generation`, and `content_epoch` fences. Unanchored intents
  (`anchored?: false`, e.g. non-buffer native panels) retain signed `delta_rows`
  while still carrying `seq` and fences for acknowledgement and ordering.
  """

  @enforce_keys [:window_id]
  defstruct window_id: 0,
            anchored?: false,
            delta_rows: 0,
            direction: :down,
            seq: 0,
            anchor_line: 0,
            anchor_offset: 0,
            buffer_sequence: 0,
            authoritative_scroll_seq: 0,
            fold_generation: 0,
            content_epoch: 0

  @type t :: %__MODULE__{
          window_id: non_neg_integer(),
          anchored?: boolean(),
          delta_rows: integer(),
          direction: :down | :up,
          seq: non_neg_integer(),
          anchor_line: non_neg_integer(),
          anchor_offset: non_neg_integer(),
          buffer_sequence: non_neg_integer(),
          authoritative_scroll_seq: non_neg_integer(),
          fold_generation: non_neg_integer(),
          content_epoch: non_neg_integer()
        }
end
