defmodule MingaEditor.RenderPipeline.WindowIntent do
  @moduledoc "Cache-free editor-owned per-window render carrier."

  alias MingaEditor.Window

  @fields [
    :accessibility_generation,
    :content,
    :fills_editor,
    :viewport,
    :cursor,
    :fold_map,
    :fold_ranges,
    :popup_meta,
    :scroll_velocity,
    :scroll_detach_cursor,
    :scroll_echo_anchor,
    :authoritative_scroll_seq,
    :horizontal_pan_ack
  ]
  @enforce_keys @fields
  defstruct @fields ++
              [
                editor_content_epoch: 0,
                anchor_sequence: nil,
                cursor_sequence: nil,
                wheel_gen: 0,
                last_wheel_auth_seq: 0,
                geometry_gen: 0,
                content_fit: nil,
                row_fit: nil,
                scroll_ack: 0,
                fold_generation: 0
              ]

  @type t :: %__MODULE__{
          accessibility_generation: pos_integer(),
          content: MingaEditor.Window.Content.t(),
          fills_editor: boolean(),
          viewport: MingaEditor.Viewport.t(),
          content_fit: {pos_integer(), pos_integer()} | nil,
          row_fit: {pos_integer(), pos_integer(), boolean(), pos_integer()} | nil,
          cursor: Minga.Buffer.position(),
          fold_map: MingaEditor.FoldMap.t(),
          fold_ranges: [Minga.Editing.Fold.Range.t()],
          popup_meta: MingaEditor.UI.Popup.Active.t() | nil,
          scroll_velocity: MingaEditor.Window.ScrollVelocity.t(),
          scroll_detach_cursor: Minga.Buffer.position() | nil,
          scroll_echo_anchor: MingaEditor.Viewport.scroll_anchor() | nil,
          authoritative_scroll_seq: non_neg_integer(),
          horizontal_pan_ack: non_neg_integer(),
          editor_content_epoch: non_neg_integer(),
          anchor_sequence: Minga.Buffer.ChangeLog.sequence() | nil,
          cursor_sequence: Minga.Buffer.ChangeLog.sequence() | nil,
          wheel_gen: non_neg_integer(),
          last_wheel_auth_seq: non_neg_integer(),
          geometry_gen: non_neg_integer(),
          scroll_ack: non_neg_integer(),
          fold_generation: non_neg_integer()
        }

  @doc """
  Captures one window for the renderer. `fold_ranges` are the ranges the window can fold by, its extension ranges and the parser's ranges of the buffer it shows (`MingaEditor.HighlightSync.fold_ranges/2`).
  """
  @spec from_window(Window.t(), [Minga.Editing.Fold.Range.t()]) :: t()
  def from_window(%Window{} = window, fold_ranges) when is_list(fold_ranges) do
    %__MODULE__{
      accessibility_generation: window.accessibility_generation,
      content: window.content,
      fills_editor: window.fills_editor,
      viewport: window.viewport,
      content_fit: window.content_fit,
      row_fit: window.row_fit,
      cursor: window.cursor,
      fold_map: window.fold_map,
      fold_ranges: fold_ranges,
      popup_meta: window.popup_meta,
      scroll_velocity: window.scroll_velocity,
      scroll_detach_cursor: window.scroll_detach_cursor,
      scroll_echo_anchor: window.scroll_echo_anchor,
      authoritative_scroll_seq: window.authoritative_scroll_seq,
      horizontal_pan_ack: window.horizontal_pan_ack,
      editor_content_epoch: window.content_epoch,
      anchor_sequence: window.anchor_sequence,
      cursor_sequence: window.cursor_sequence,
      wheel_gen: window.wheel_gen,
      last_wheel_auth_seq: window.last_wheel_auth_seq,
      geometry_gen: window.geometry_gen,
      scroll_ack: window.scroll_ack,
      fold_generation: window.fold_generation
    }
  end
end
